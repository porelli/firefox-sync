-- SYNC_ALLOWED_ACCOUNTS, invite-only Sync (docs/limits.md#sync_allowed_accounts), and the
-- recount of the nodes' load: applied by db_init.sh after db_init.sql, every start. db_init.sh
-- creates sync_refused_accounts first (its engine depends on the server), and appends the
-- statements of the setting: the list, on or off, and the trigger, which exists only while
-- the allowlist is on.

-- the account ids (the uid of a Mozilla account, the part before the @ of the tokenserver's
-- email) that may start to sync.
-- The collations: a routine's parameters and variables are in the database's default collation,
-- a table made with only DEFAULT CHARSET=utf8mb4 in the server's default for utf8mb4
-- (utf8mb4_uca1400_ai_ci on MariaDB 11.2 and later, utf8mb4_0900_ai_ci on MySQL 8 and later).
-- The two differ on a database or server with its own collation-server or COLLATE (a database
-- of a MySQL 5.7-era or distribution configuration, or made in utf8mb4 before the server's
-- upgrade; not a latin1 one, where the Unicode side wins), and comparing them is an error
-- (1267, Illegal mix of collations): every sign-up and every change of the lists failed then. So the comparisons below name theirs, utf8mb4_bin: the uids are
-- lowercase hexadecimal (and '*dropped*'), stored lowercased, so a binary comparison is exact.
-- This table and sync_refused_accounts (db_init.sh) are made in utf8mb4_bin too: the same on
-- every server (MariaDB and MySQL, any version), their primary key used by those comparisons,
-- and binary wins over any other utf8mb4 collation where one is compared with another table.
-- The tables of before keep theirs (no ALTER at every start): the named comparisons work with
-- any of them.
CREATE TABLE IF NOT EXISTS sync_allowed_accounts (
    uid VARCHAR(32) PRIMARY KEY,
    note VARCHAR(255) NOT NULL DEFAULT '',
    added_at BIGINT NOT NULL,
    added_by VARCHAR(255) NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- Called by the trigger BeforeInsertAllowedUser, before BeforeInsertUser (SYNC_MAX_USERS): an
-- account not on the list is refused whether or not there is room, and recorded in
-- sync_refused_accounts, where the admin UI shows it as pending. That table is Aria (MariaDB)
-- or MyISAM (MySQL) where it can be (db_init.sh): its row stays when SIGNAL undoes the INSERT
-- into users. An email that has a row already is no new account (a keys change adds a row for
-- it, as do the accounts from before the allowlist): never refused here. At most 1000 accounts
-- are kept: a new one takes the place of the oldest pending one whose event the admin UI wrote
-- (never a rejected one, never one not reported yet); when there is none, it is refused
-- without a record, counted in the row '*dropped*' (no uid: 32 hexadecimal characters), which
-- the admin UI shows. 'allowed_accounts' not 'on' (or no row): everyone gets in.
-- (While this is replaced at a start, the trigger finds no procedure: an INSERT fails then,
-- it is never let in unchecked.)
-- The email is compared in utf8mb4_general_ci, named, as in CheckUserLimit (db_init.sql): users is
-- upstream's table, maybe in another collation than new_email's (above).
DROP PROCEDURE IF EXISTS ffs_check_allowed_account;

DELIMITER //
CREATE PROCEDURE ffs_check_allowed_account(IN new_email VARCHAR(255))
BEGIN
    DECLARE account VARCHAR(255);
    DECLARE now_ms BIGINT;
    DECLARE keep INT;

    IF EXISTS (SELECT 1 FROM config WHERE config_key = 'allowed_accounts' AND config_value = 'on')
       AND NOT EXISTS (SELECT 1 FROM users WHERE email = CONVERT(new_email USING utf8mb4) COLLATE utf8mb4_general_ci) THEN
        SET account = LOWER(SUBSTRING_INDEX(new_email, '@', 1));
        IF NOT EXISTS (SELECT 1 FROM sync_allowed_accounts WHERE uid = CONVERT(account USING utf8mb4) COLLATE utf8mb4_bin) THEN
            SET now_ms = CAST(UNIX_TIMESTAMP(CURRENT_TIMESTAMP(3)) * 1000 AS SIGNED);
            SET account = LEFT(account, 64);
            SET keep = 1;
            IF NOT EXISTS (SELECT 1 FROM sync_refused_accounts WHERE uid = CONVERT(account USING utf8mb4) COLLATE utf8mb4_bin)
               AND (SELECT COUNT(*) FROM sync_refused_accounts WHERE uid <> '*dropped*') >= 1000 THEN
                DELETE FROM sync_refused_accounts
                WHERE uid <> '*dropped*' AND rejected_at IS NULL AND reported_at IS NOT NULL
                ORDER BY last_at, uid LIMIT 1;
                IF ROW_COUNT() = 0 THEN
                    SET keep = 0;
                    INSERT INTO sync_refused_accounts (uid, first_at, last_at, attempts, reported_at)
                    VALUES ('*dropped*', now_ms, now_ms, 1, now_ms)
                    ON DUPLICATE KEY UPDATE last_at = now_ms, attempts = attempts + 1;
                END IF;
            END IF;
            IF keep = 1 THEN
                INSERT INTO sync_refused_accounts (uid, first_at, last_at, attempts)
                VALUES (account, now_ms, now_ms, 1)
                ON DUPLICATE KEY UPDATE last_at = now_ms, attempts = attempts + 1;
            END IF;
            SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Account not on the allowlist (SYNC_ALLOWED_ACCOUNTS)';
        END IF;
    END IF;
END //
DELIMITER ;

-- What the admin UI changes, with the privileges of this user (its own has SELECT here, and
-- EXECUTE on these procedures, given by db_init.sh after this file: none on the four that
-- change the lists with ADMIN_ACCESS_EXTERNAL): with SYNC_ALLOWED_ACCOUNTS=admin or initial:
-- allow an account (Approve, Allow a uid), remove it from the list, reject a pending one;
-- and always: mark a refusal as alerted, recount the load of a node
DROP PROCEDURE IF EXISTS ffs_allow_account;

DELIMITER //
CREATE PROCEDURE ffs_allow_account(IN account VARCHAR(64), IN account_note VARCHAR(255), IN by_whom VARCHAR(255))
BEGIN
    IF account IS NULL OR LOWER(account) NOT REGEXP '^[0-9a-f]{32}$' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'an account id is 32 hexadecimal characters';
    END IF;
    INSERT INTO sync_allowed_accounts (uid, note, added_at, added_by)
    VALUES (LOWER(account), COALESCE(account_note, ''), CAST(UNIX_TIMESTAMP(CURRENT_TIMESTAMP(3)) * 1000 AS SIGNED), by_whom)
    ON DUPLICATE KEY UPDATE note = VALUES(note);
    DELETE FROM sync_refused_accounts WHERE uid = CONVERT(LOWER(account) USING utf8mb4) COLLATE utf8mb4_bin;
END //
DELIMITER ;

DROP PROCEDURE IF EXISTS ffs_remove_allowed_account;

DELIMITER //
CREATE PROCEDURE ffs_remove_allowed_account(IN account VARCHAR(64))
BEGIN
    DELETE FROM sync_allowed_accounts WHERE uid = CONVERT(LOWER(account) USING utf8mb4) COLLATE utf8mb4_bin;
END //
DELIMITER ;

DROP PROCEDURE IF EXISTS ffs_reject_account;

DELIMITER //
CREATE PROCEDURE ffs_reject_account(IN account VARCHAR(64), IN by_whom VARCHAR(255))
BEGIN
    UPDATE sync_refused_accounts
    SET rejected_at = CAST(UNIX_TIMESTAMP(CURRENT_TIMESTAMP(3)) * 1000 AS SIGNED), rejected_by = by_whom
    WHERE uid = CONVERT(LOWER(account) USING utf8mb4) COLLATE utf8mb4_bin AND rejected_at IS NULL;
END //
DELIMITER ;

-- the admin UI's event of a refusal is written: no second one, after a restart neither
DROP PROCEDURE IF EXISTS ffs_mark_refusal_reported;

DELIMITER //
CREATE PROCEDURE ffs_mark_refusal_reported(IN account VARCHAR(64))
BEGIN
    UPDATE sync_refused_accounts
    SET reported_at = CAST(UNIX_TIMESTAMP(CURRENT_TIMESTAMP(3)) * 1000 AS SIGNED)
    WHERE uid = CONVERT(account USING utf8mb4) COLLATE utf8mb4_bin AND reported_at IS NULL;
END //
DELIMITER ;

-- The load of the nodes of sync-1.5 counted again from their accounts: the tokenserver adds one
-- to current_load (and takes one from available) before it inserts a new account's row
-- (allocate_user: add_user_to_node, then post_user, each on its own), and nothing takes it
-- back when the INSERT is refused, by the allowlist or by SYNC_MAX_USERS: every refused try
-- would fill the node a little more. The load is the accounts assigned to the node: its
-- emails with a row that is not replaced, as the tokenserver counts one per allocation (a
-- keys change adds a row, not a load). What was counted too much goes back to available
-- (within capacity), on the nodes in use. node_url: that node only (with or without a trailing
-- /, as SYNC_PUBLIC_URL may have it); NULL: every node (the init container, at every start).
-- A recount between the tokenserver's add_user_to_node and its INSERT does not see that account
-- yet: the load is one low until the next recount (minutes), harmless at any real capacity.
-- The tokenserver takes no lock this could wait for (each statement on its own), so it is not
-- tried: the next recount corrects it.
-- The node URL is compared in utf8mb4_general_ci, named: nodes is upstream's table, in the collation
-- of the server it was created on (utf8mb4_0900_ai_ci on MySQL 8 and later, utf8mb4_general_ci on
-- MariaDB before 11.2; docs/migrating.md moves it here as it is), node_url in this database's
-- (utf8mb4_uca1400_ai_ci on MariaDB 11.2 and later). Two such collations in one = are an error
-- (1267, Illegal mix of collations), even with node_url NULL: the init container stopped there.
-- Named, it wins over the column's, case-insensitive as before, on MariaDB and MySQL.
DROP PROCEDURE IF EXISTS ffs_resync_node_load;

DELIMITER //
CREATE PROCEDURE ffs_resync_node_load(IN node_url VARCHAR(255))
BEGIN
    START TRANSACTION;
    -- (two statements: MySQL does not say in which order a multi-table UPDATE assigns)
    UPDATE nodes n
    JOIN services s ON s.service = 'sync-1.5' AND n.service = s.id
    LEFT JOIN (SELECT nodeid, COUNT(DISTINCT email) AS real_load FROM users WHERE replaced_at IS NULL GROUP BY nodeid) u ON u.nodeid = n.id
    SET n.available = GREATEST(0, LEAST(n.available + GREATEST(n.current_load - COALESCE(u.real_load, 0), 0), n.capacity - COALESCE(u.real_load, 0)))
    WHERE (node_url IS NULL OR TRIM(TRAILING '/' FROM n.node) = TRIM(TRAILING '/' FROM CONVERT(node_url USING utf8mb4)) COLLATE utf8mb4_general_ci) AND n.downed = 0 AND n.current_load <> COALESCE(u.real_load, 0);
    UPDATE nodes n
    JOIN services s ON s.service = 'sync-1.5' AND n.service = s.id
    LEFT JOIN (SELECT nodeid, COUNT(DISTINCT email) AS real_load FROM users WHERE replaced_at IS NULL GROUP BY nodeid) u ON u.nodeid = n.id
    SET n.current_load = COALESCE(u.real_load, 0)
    WHERE (node_url IS NULL OR TRIM(TRAILING '/' FROM n.node) = TRIM(TRAILING '/' FROM CONVERT(node_url USING utf8mb4)) COLLATE utf8mb4_general_ci) AND n.current_load <> COALESCE(u.real_load, 0);
    COMMIT;
END //
DELIMITER ;
