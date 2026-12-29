-- Gives an account back the uploaded profile picture whose row the profile server deleted
-- (issue #31, docs/troubleshooting.md#a-profile-picture-goes-back-to-the-letter-avatar). Run it
-- only with an accounts image that has the fix: else the next profile load deletes it again.
-- avatar-restore.sh --uid UID --id ID --base FXA_PROFILE_URL prints the SET line of its inputs
-- (as hex) and then this file:
--   @uid   the account's uid, from avatar-owners.sh
--   @id    the picture's id, the name of its file in the profile images (the SQL can't see them)
--   @base  FXA_PROFILE_URL, under which the profile server stored its avatars
-- It changes nothing unless the account exists, avatars are stored under @base, and the id is
-- free or already this account's upload; never another account's picture or a letter avatar.
-- It selects the picture, replacing the account's avatar. It prints what it did and the avatar
-- selected before, and when it changed something, the SQL that undoes it (the selection put
-- back only while the restored picture is still selected). Run again, it changes nothing more.

SET @uid = LOWER(TRIM(@uid));
SET @id = LOWER(TRIM(@id));
SET @base = TRIM(TRAILING '/' FROM TRIM(@base));
SET @acct = (SELECT uid FROM fxa.accounts WHERE @uid REGEXP '^[0-9a-f]{32}$' AND uid = UNHEX(@uid));
SET @bid = IF(@id REGEXP '^[0-9a-f]{32}$', UNHEX(@id), NULL);
-- @base must be where stored avatars are: a letter avatar (<base>/v1/avatar/<letter>) or an
-- upload (<base>/img/a/<id>), compared without case (LOWER); the URL written then takes their
-- case. Both sides are converted to utf8mb4, so they compare in its default collation: the
-- column may have any (utf8mb3 upstream, another utf8mb4 one after a conversion), and on MySQL
-- two different utf8mb4 collations can't be compared (ERROR 1267)
SET @stored = (SELECT CONVERT(LEFT(url, CHAR_LENGTH(@base)) USING utf8mb4) FROM fxa_profile.avatars
  WHERE LOWER(@base) REGEXP '^https?://[^/]+'
    AND (LOWER(CONVERT(LEFT(url, CHAR_LENGTH(@base) + 11) USING utf8mb4)) = LOWER(CONCAT(@base, '/v1/avatar/'))
      OR LOWER(CONVERT(LEFT(url, CHAR_LENGTH(@base) + 7) USING utf8mb4)) = LOWER(CONCAT(@base, '/img/a/')))
  LIMIT 1);
SET @base_ok = @stored IS NOT NULL;
SET @url = CONCAT(COALESCE(@stored, @base), '/img/a/', @id);
SET @go = @acct IS NOT NULL AND @bid IS NOT NULL AND @base_ok;
-- the row of that id: none, this account's, or another account's
SET @row_url = (SELECT CONVERT(url USING utf8mb4) FROM fxa_profile.avatars WHERE id = @bid AND userId = @acct);
SET @row_other = EXISTS (SELECT 1 FROM fxa_profile.avatars WHERE id = @bid AND userId <> @acct);
SET @upload = @row_url IS NULL OR @row_url LIKE '%/img/a/%';
-- the avatar the account has selected now
SET @prev = (SELECT avatarId FROM fxa_profile.avatar_selected WHERE userId = @acct);

-- the row, for a free id
INSERT INTO fxa_profile.avatars (id, url, userId, providerId)
  SELECT @bid, @url, @acct, p.id FROM fxa_profile.avatar_providers p
  WHERE p.name = 'fxa' AND @go AND @row_url IS NULL AND NOT @row_other;
SET @inserted = ROW_COUNT();

-- selected: this account's upload of that id (also a row kept but not selected, as accounts
-- images before v1.344.0 left it)
INSERT INTO fxa_profile.avatar_selected (userId, avatarId)
  SELECT userId, id FROM fxa_profile.avatars WHERE id = @bid AND userId = @acct AND url LIKE '%/img/a/%' AND @go
  ON DUPLICATE KEY UPDATE avatarId = VALUES(avatarId);
SET @selected = ROW_COUNT();

SET @shown = CONCAT(COALESCE(@row_url, @url), ' for uid ', @uid, ' (',
  IF(@prev IS NULL, 'none selected before', CONCAT('selected before: ', LOWER(HEX(@prev)))), ')');
-- the undo: the selection from before put back only while the restored picture is still the
-- one selected (a newer upload stays) and its row is still there, then the row deleted if it
-- was put back, or else the restored picture's selection deleted if it is still there (none
-- selected, as after a put back, when the avatar from before is gone). Run twice, it changes
-- nothing more
SET @prev_hex = LOWER(HEX(@prev));
SET @sel_back = IF(@prev IS NULL, NULL, CONCAT('UPDATE fxa_profile.avatar_selected SET avatarId = UNHEX(''', @prev_hex,
  ''') WHERE userId = UNHEX(''', @uid, ''') AND avatarId = UNHEX(''', @id, ''') AND EXISTS (SELECT 1 FROM fxa_profile.avatars WHERE id = UNHEX(''',
  @prev_hex, '''));'));
SET @undo = CASE
  WHEN @inserted > 0 THEN CONCAT_WS(' ', @sel_back,
    CONCAT('DELETE FROM fxa_profile.avatars WHERE id = UNHEX(''', @id, ''') AND userId = UNHEX(''', @uid, ''');'))
  WHEN @selected > 0 THEN CONCAT_WS(' ', @sel_back,
    CONCAT('DELETE FROM fxa_profile.avatar_selected WHERE userId = UNHEX(''', @uid, ''') AND avatarId = UNHEX(''', @id, ''');'))
END;
SELECT CASE
  WHEN @acct IS NULL THEN 'nothing changed: no account with that uid'
  WHEN @bid IS NULL THEN 'nothing changed: the id is not 32 hex characters'
  WHEN NOT @base_ok THEN 'nothing changed: no avatar is stored under that @base, set it to FXA_PROFILE_URL'
  WHEN @row_other THEN 'nothing changed: that id is another account''s picture'
  WHEN NOT @upload THEN 'nothing changed: that id is not an uploaded picture of this account (a letter avatar, or another provider''s)'
  WHEN @inserted > 0 THEN CONCAT('put back and selected ', @shown, ': now drop the profile cache of that uid')
  WHEN @selected > 0 THEN CONCAT('selected ', @shown, ': now drop the profile cache of that uid')
  ELSE CONCAT('nothing changed: ', COALESCE(@row_url, @url), ' for uid ', @uid, ' is already selected')
END AS result;
SELECT @undo AS `undo` FROM DUAL WHERE @undo IS NOT NULL;
