{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}

module Simplex.Chat.Store.Postgres.Migrations.M20261205_contact_duress where

import Data.Text (Text)
import Text.RawString.QQ (r)

-- | own_* is this user's duress key pair, to which the contact wraps their vault keys;
-- peer_setup is the contact's phrase record (JSON), checked when they unlock their chat;
-- a later setup waits in peer_setup_pending until this user accepts it in person.
-- peer_decoy is the contact's decoy, sealed under their decoy key; peer_decoy_open is that decoy,
-- opened when they unlock under duress, kept until this user clears the alert.
-- wrapped_vault_keys and vault_a/vault_b are this user's own vaults; session_key is set only
-- while this user's chat is unlocked, and unlock_sent (at unlock_sent_at) while an unlock awaits the contact's key.
-- peer_decision_pending: the contact's unlock had no code word, and this user decides how to answer it;
-- peer_decoy_end: the time up to which the contact's made-up history has lines.
-- mirror_active: the contact is under duress, and this user's chat shows the made-up history; mirror_vault
-- keeps it while it is not shown, real_local this user's own items while it is, both under mirror_key.
m20261205_contact_duress :: Text
m20261205_contact_duress =
  [r|
CREATE TABLE contact_duress(
  contact_duress_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id BIGINT NOT NULL REFERENCES users ON DELETE CASCADE,
  contact_id BIGINT NOT NULL REFERENCES contacts ON DELETE CASCADE,
  own_public_key BYTEA,
  own_private_key BYTEA,
  peer_public_key BYTEA,
  peer_setup TEXT,
  peer_setup_pending TEXT,
  peer_pending_unlock BYTEA,
  peer_decoy BYTEA,
  peer_decoy_open TEXT,
  peer_alert SMALLINT NOT NULL DEFAULT 0,
  wrapped_vault_keys BYTEA,
  vault_a BYTEA,
  vault_b BYTEA,
  session_key BYTEA,
  unlock_sent SMALLINT NOT NULL DEFAULT 0,
  unlock_sent_at TIMESTAMPTZ,
  peer_decision_pending SMALLINT NOT NULL DEFAULT 0,
  peer_decoy_end TIMESTAMPTZ,
  mirror_active SMALLINT NOT NULL DEFAULT 0,
  mirror_key BYTEA,
  mirror_vault BYTEA,
  real_local BYTEA,
  created_at TIMESTAMPTZ NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL
);

CREATE UNIQUE INDEX idx_contact_duress_contact_id ON contact_duress(contact_id);

CREATE INDEX idx_contact_duress_user_id ON contact_duress(user_id);
|]

down_m20261205_contact_duress :: Text
down_m20261205_contact_duress =
  [r|
DROP INDEX idx_contact_duress_user_id;

DROP INDEX idx_contact_duress_contact_id;

DROP TABLE contact_duress;
|]
