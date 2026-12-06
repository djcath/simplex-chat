{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

-- | Per-session duress code words with peer-held history keys.
--
-- Threat model: an adversary who controls the user's phone, or coerces the user,
-- must not learn whether the phrase typed at the start of a session was the clear
-- phrase or the duress phrase, and must not be able to test guesses on the device.
-- So the user's own device holds nothing that depends on the user's phrases:
-- only the peer's device stores their salted hashes and decides the outcome.
--
-- Each chat keeps two history vaults on the device, real and decoy, both always of
-- one fixed size whatever they hold, in random order. Their keys are wrapped once to the peer's duress public key
-- and then dropped, so the device alone opens neither vault. At the start of each
-- session the peer's device returns the real key for a clear phrase, and the decoy
-- key for the duress phrase, a wrong phrase or none. The device keeps the returned key
-- until the session ends and then re-seals only the vault it opened: a duress session
-- never needs, and never has, the real key.
module Simplex.Chat.Duress
  ( DuressError (..),
    DuressKeyPair (..),
    VaultKey,
    VaultKeys (..),
    WrappedVaultKeys (..),
    SealedVaults (..),
    PhraseHash (..),
    PhraseRecord (..),
    PhraseCheck (..),
    UnlockAnswer (..),
    maxClearPhrases,
    maxScannedWords,
    maxVaultContent,
    newDuressKeyPair,
    newPhraseRecord,
    newVaultKeys,
    vaultKeyBytes,
    vaultKeyFromBytes,
    wrapVaultKeys,
    sealVaults,
    resealVault,
    openVault,
    sealDecoyCopy,
    openDecoyCopy,
    sealAdditions,
    openAdditions,
    maxAdditionsContent,
    sealLocal,
    openLocal,
    chooseKey,
    checkPhrase,
    answerUnlock,
    normalizeWords,
    maskPhraseWords,
  )
where

import Control.Monad (unless, when)
import Crypto.Cipher.ChaChaPoly1305 (Nonce)
import qualified Crypto.Cipher.ChaChaPoly1305 as CP
import Crypto.Error (CryptoFailable (..), eitherCryptoError)
import Crypto.Hash.Algorithms (SHA256)
import qualified Crypto.KDF.Argon2 as Argon2
import qualified Crypto.KDF.HKDF as HKDF
import qualified Crypto.MAC.Poly1305 as Poly1305
import qualified Crypto.PubKey.Curve25519 as X25519
import Crypto.Random (getRandomBytes)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteArray (ScrubbedBytes, constEq)
import qualified Data.ByteArray as BA
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.Char (isAlphaNum)
import Data.List (find, findIndex, nub, tails)
import Data.Maybe (isJust, mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Normalize as TN
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word8)

data DuressError
  = DEPhraseTooShort
  | DEPhraseTooLong
  | DEPhrasesNotDistinct
  | DENoClearPhrases
  | DETooManyClearPhrases
  | DEBadPublicKey
  | DEBadSecretKey
  | DEBadWrappedKeys
  | DEVaultKeyMismatch
  | DEVaultFull
  | DECrypto String
  deriving (Eq, Show)

data DuressKeyPair = DuressKeyPair
  { duressPublicKey :: ByteString,
    duressSecretKey :: ScrubbedBytes
  }

newtype VaultKey = VaultKey ScrubbedBytes

instance Eq VaultKey where
  VaultKey a == VaultKey b = constEq a b

instance Show VaultKey where
  show _ = "VaultKey <hidden>"

data VaultKeys = VaultKeys
  { realKey :: VaultKey,
    decoyKey :: VaultKey
  }
  deriving (Show)

-- | Both vault keys, wrapped to the peer's duress public key; opaque to the owner.
newtype WrappedVaultKeys = WrappedVaultKeys {unWrappedVaultKeys :: ByteString}
  deriving (Eq, Show)

-- | Two sealed vaults of equal length, in random order: position reveals nothing.
data SealedVaults = SealedVaults
  { vaultA :: ByteString,
    vaultB :: ByteString
  }
  deriving (Eq, Show)

data PhraseHash = PhraseHash
  { phraseWords :: Int,
    phraseHash :: ByteString
  }
  deriving (Eq, Show)

-- | Hashes of one person's phrases, sent once at setup and stored only by their peer.
-- Clear phrases can be used again: a phrase logged by spyware does not unlock the next session.
data PhraseRecord = PhraseRecord
  { phraseSalt :: ByteString,
    clearPhrases :: [PhraseHash],
    duressPhrase :: PhraseHash
  }
  deriving (Eq, Show)

data PhraseCheck = PCClear | PCDuress | PCNotFound
  deriving (Eq, Show)

data UnlockAnswer = UnlockAnswer
  { returnedKey :: VaultKey,
    phraseCheck :: PhraseCheck,
    -- | True for anything but a clear phrase: the peer's app shows its owner the private alert cue.
    duressAlert :: Bool,
    remainingPhrases :: PhraseRecord,
    -- | the words of a matched clear phrase, which the peer's device masks in the stored message
    clearWords :: Maybe [Text]
  }

maxClearPhrases :: Int
maxClearPhrases = 5

-- | A code word is one word of 4 or more letters. One word is easy to use under pressure, but a
-- dictionary word can be guessed from its hash on a seized peer's phone, so hashing is slow.
minPhraseWords, maxPhraseWords, minPhraseLetters :: Int
minPhraseWords = 1
maxPhraseWords = 1
minPhraseLetters = 4

-- | Only the first word of the first message is the code word: one hash per check.
maxScannedWords :: Int
maxScannedWords = 1

vaultKeyLen, nonceLen, tagLen, saltLen, hashLen :: Int
vaultKeyLen = 32
nonceLen = 12
tagLen = 16
saltLen = 16
hashLen = 32

newDuressKeyPair :: IO DuressKeyPair
newDuressKeyPair = do
  sk <- X25519.generateSecretKey
  pure DuressKeyPair {duressPublicKey = BA.convert $ X25519.toPublic sk, duressSecretKey = BA.convert sk}

-- | Run on the owner's device at setup; the result is sent to the peer and not kept.
newPhraseRecord :: [Text] -> Text -> IO (Either DuressError PhraseRecord)
newPhraseRecord clear duress = case validatePhrases clear duress of
  Left e -> pure $ Left e
  Right (clearWs, duressWs) -> do
    phraseSalt <- getRandomBytes saltLen
    pure $ do
      clearPhrases <- mapM (hashPhrase phraseSalt) clearWs
      duressPhrase <- hashPhrase phraseSalt duressWs
      pure PhraseRecord {phraseSalt, clearPhrases, duressPhrase}

validatePhrases :: [Text] -> Text -> Either DuressError ([[Text]], [Text])
validatePhrases clear duress = do
  when (null clear) $ Left DENoClearPhrases
  when (length clear > maxClearPhrases) $ Left DETooManyClearPhrases
  clearWs <- mapM validPhrase clear
  duressWs <- validPhrase duress
  let allWs = duressWs : clearWs
  unless (length (nub allWs) == length allWs) $ Left DEPhrasesNotDistinct
  pure (clearWs, duressWs)
  where
    validPhrase p = do
      let ws = normalizeWords p
      when (length ws < minPhraseWords || sum (map T.length ws) < minPhraseLetters) $ Left DEPhraseTooShort
      when (length ws > maxPhraseWords) $ Left DEPhraseTooLong
      pure ws

-- | NFKC first, so the same phrase typed on different keyboards gives the same words.
normalizeWords :: Text -> [Text]
normalizeWords = T.words . T.map (\c -> if isAlphaNum c then c else ' ') . T.toLower . TN.normalize TN.NFKC

hashPhrase :: ByteString -> [Text] -> Either DuressError PhraseHash
hashPhrase salt ws = PhraseHash (length ws) <$> argon2 salt (T.unwords ws)

argon2 :: ByteString -> Text -> Either DuressError ByteString
argon2 salt p = cryptoE $ Argon2.hash opts (encodeUtf8 p) salt hashLen
  where
    opts = Argon2.Options {Argon2.iterations = 3, Argon2.memory = 65536, Argon2.parallelism = 1, Argon2.variant = Argon2.Argon2id, Argon2.version = Argon2.Version13}

newVaultKeys :: IO VaultKeys
newVaultKeys = VaultKeys <$> newKey <*> newKey
  where
    newKey = VaultKey <$> getRandomBytes vaultKeyLen

vaultKeyBytes :: VaultKey -> ByteString
vaultKeyBytes (VaultKey k) = BA.convert k

vaultKeyFromBytes :: ByteString -> Maybe VaultKey
vaultKeyFromBytes bs
  | B.length bs == vaultKeyLen = Just $ VaultKey $ BA.convert bs
  | otherwise = Nothing

-- | Run once, when both parties have exchanged their setup. The caller then drops both keys:
-- from this point only the peer can return either of them.
wrapVaultKeys :: ByteString -> VaultKeys -> IO (Either DuressError WrappedVaultKeys)
wrapVaultKeys peerPub VaultKeys {realKey = VaultKey r, decoyKey = VaultKey d} =
  case cryptoE (X25519.publicKey peerPub) of
    Left _ -> pure $ Left DEBadPublicKey
    Right pk -> do
      eph <- X25519.generateSecretKey
      nonce <- getRandomBytes nonceLen
      let ephPub = BA.convert (X25519.toPublic eph) :: ByteString
          shared = X25519.dh pk eph
          key = wrapKey shared ephPub peerPub
          plain = BA.convert r <> BA.convert d :: ByteString
      pure $
        if lowOrder shared
          then Left DEBadPublicKey
          else (\ct -> WrappedVaultKeys $ ephPub <> nonce <> ct) <$> aeadSeal key nonce wrapAD plain

unwrapVaultKeys :: DuressKeyPair -> WrappedVaultKeys -> Either DuressError VaultKeys
unwrapVaultKeys DuressKeyPair {duressPublicKey, duressSecretKey} (WrappedVaultKeys w) = do
  let (ephPub, rest) = B.splitAt 32 w
      (nonce, ct) = B.splitAt nonceLen rest
  unless (B.length ct == 2 * vaultKeyLen + tagLen) $ Left DEBadWrappedKeys
  sk <- either (const $ Left DEBadSecretKey) Right $ cryptoE (X25519.secretKey duressSecretKey)
  epk <- either (const $ Left DEBadWrappedKeys) Right $ cryptoE (X25519.publicKey ephPub)
  let shared = X25519.dh epk sk
      key = wrapKey shared ephPub duressPublicKey
  when (lowOrder shared) $ Left DEBadWrappedKeys
  plain <- maybe (Left DEBadWrappedKeys) Right =<< aeadOpen key nonce wrapAD ct
  let (r, d) = B.splitAt vaultKeyLen plain
  pure VaultKeys {realKey = VaultKey $ BA.convert r, decoyKey = VaultKey $ BA.convert d}

-- | A low-order public key gives an all-zero shared secret, which anyone could derive.
lowOrder :: X25519.DhSecret -> Bool
lowOrder shared = constEq (BA.convert shared :: ByteString) (B.replicate 32 0)

wrapKey :: X25519.DhSecret -> ByteString -> ByteString -> ScrubbedBytes
wrapKey shared ephPub peerPub = HKDF.expand (HKDF.extract (ephPub <> peerPub) shared :: HKDF.PRK SHA256) ("veil duress wrap v1" :: ByteString) 32

wrapAD, vaultAD, decoyCopyAD, additionsAD, localAD :: ByteString
wrapAD = "veil.duress.wrap.v1"
vaultAD = "veil.duress.vault.v1"
decoyCopyAD = "veil.duress.decoy.v1"
additionsAD = "veil.duress.additions.v1"
localAD = "veil.duress.local.v1"

-- | Seals the initial real and decoy history in random order.
sealVaults :: VaultKeys -> ByteString -> ByteString -> IO (Either DuressError SealedVaults)
sealVaults VaultKeys {realKey, decoyKey} real decoy = do
  r_ <- sealVault realKey real
  d_ <- sealVault decoyKey decoy
  case (,) <$> r_ <*> d_ of
    Left e -> pure $ Left e
    Right (r, d) -> do
      swap <- odd . B.head <$> getRandomBytes 1
      pure $ Right $ if swap then SealedVaults d r else SealedVaults r d

-- | Re-seals, with new content, whichever vault the session key opens. The other vault is unchanged.
resealVault :: VaultKey -> ByteString -> SealedVaults -> IO (Either DuressError SealedVaults)
resealVault key content vaults@SealedVaults {vaultA, vaultB} = case vaultSlot key vaults of
  Nothing -> pure $ Left DEVaultKeyMismatch
  Just useA ->
    sealVault key content >>= \case
      Left e -> pure $ Left e
      Right new -> pure $ Right $ if useA then SealedVaults new vaultB else SealedVaults vaultA new

-- | Every vault is padded inside its ciphertext to vaultSize, so a key that opens one vault shows
-- the whole blob in use: no vault's size says anything about the other's content.
sealVault :: VaultKey -> ByteString -> IO (Either DuressError ByteString)
sealVault (VaultKey k) plain
  | B.length plain > maxVaultContent = pure $ Left DEVaultFull
  | otherwise = do
      nonce <- getRandomBytes nonceLen
      pure $ (nonce <>) <$> aeadSeal k nonce vaultAD (pad vaultSize plain)

vaultSize :: Int
vaultSize = 4 * 1024 * 1024

-- | The most a vault holds; the store keeps the newest items that fit.
maxVaultContent :: Int
maxVaultContent = vaultSize - 4

-- | The owner's device does not know which vault a returned key opens; it shows whichever opens.
openVault :: VaultKey -> SealedVaults -> Maybe ByteString
openVault key SealedVaults {vaultA, vaultB} = case openBlob key vaultA of
  Just p -> Just p
  Nothing -> openBlob key vaultB

-- | The decoy, sealed for the contact under the decoy key: the contact's device can open it only
-- after unwrapping that key to answer a duress unlock, so at any other time it learns nothing.
sealDecoyCopy :: VaultKey -> ByteString -> IO (Either DuressError ByteString)
sealDecoyCopy (VaultKey k) plain = do
  nonce <- getRandomBytes nonceLen
  pure $ (nonce <>) <$> aeadSeal k nonce decoyCopyAD plain

openDecoyCopy :: VaultKey -> ByteString -> Maybe ByteString
openDecoyCopy (VaultKey k) blob =
  let (nonce, ct) = B.splitAt nonceLen blob
   in either (const Nothing) id $ aeadOpen k nonce decoyCopyAD ct

-- | New made-up lines that the peer sends with every key, sealed under that key and padded to one size:
-- empty for the real key, so that both answers look the same.
sealAdditions :: VaultKey -> ByteString -> IO (Either DuressError ByteString)
sealAdditions (VaultKey k) plain
  | B.length plain > maxAdditionsContent = pure $ Left DEVaultFull
  | otherwise = do
      nonce <- getRandomBytes nonceLen
      pure $ (nonce <>) <$> aeadSeal k nonce additionsAD (pad additionsSize plain)

openAdditions :: VaultKey -> ByteString -> Maybe ByteString
openAdditions (VaultKey k) blob =
  let (nonce, ct) = B.splitAt nonceLen blob
   in either (const Nothing) (>>= unpad) $ aeadOpen k nonce additionsAD ct

additionsSize :: Int
additionsSize = 16384

maxAdditionsContent :: Int
maxAdditionsContent = additionsSize - 4

-- | A history kept on the device under a key the device holds: the contact's own chat while the
-- made-up history is shown in it. It protects against nothing on that device; it keeps the two apart.
sealLocal :: VaultKey -> ByteString -> IO (Either DuressError ByteString)
sealLocal (VaultKey k) plain = do
  nonce <- getRandomBytes nonceLen
  pure $ (nonce <>) <$> aeadSeal k nonce localAD plain

openLocal :: VaultKey -> ByteString -> Maybe ByteString
openLocal (VaultKey k) blob =
  let (nonce, ct) = B.splitAt nonceLen blob
   in either (const Nothing) id $ aeadOpen k nonce localAD ct

-- | The peer's answer when its owner decides: the real key, or the decoy key.
chooseKey :: DuressKeyPair -> WrappedVaultKeys -> Bool -> Either DuressError VaultKey
chooseKey kp wrapped real = (\VaultKeys {realKey, decoyKey} -> if real then realKey else decoyKey) <$> unwrapVaultKeys kp wrapped

vaultSlot :: VaultKey -> SealedVaults -> Maybe Bool
vaultSlot key SealedVaults {vaultA, vaultB}
  | isJust (openBlob key vaultA) = Just True
  | isJust (openBlob key vaultB) = Just False
  | otherwise = Nothing

openBlob :: VaultKey -> ByteString -> Maybe ByteString
openBlob (VaultKey k) blob =
  let (nonce, rest) = B.splitAt nonceLen blob
   in either (const Nothing) (>>= unpad) $ aeadOpen k nonce vaultAD rest

pad :: Int -> ByteString -> ByteString
pad size bs = encodeLen (B.length bs) <> bs <> B.replicate (size - 4 - B.length bs) 0

unpad :: ByteString -> Maybe ByteString
unpad bs = case B.unpack (B.take 4 bs) of
  [a, b, c, d]
    | n <= B.length bs - 4 -> Just $ B.take n $ B.drop 4 bs
    where
      n = foldl (\acc w -> (acc `shiftL` 8) .|. fromIntegral w) 0 [a, b, c, d]
  _ -> Nothing

encodeLen :: Int -> ByteString
encodeLen n = B.pack [byte 24, byte 16, byte 8, byte 0]
  where
    byte s = fromIntegral ((n `shiftR` s) .&. 0xff) :: Word8

-- | Checks the first word of a message against the duress word and the clear code words.
-- The duress phrase wins when both appear. Clear phrases can be used again, so the peer's device
-- masks a matched one in the message it stores (maskPhraseWords).
checkPhrase :: PhraseRecord -> Text -> Either DuressError (PhraseCheck, PhraseRecord)
checkPhrase record msg = (\(c, r, _) -> (c, r)) <$> checkPhraseWords record msg

-- | As checkPhrase, also with the words of a matched clear phrase.
checkPhraseWords :: PhraseRecord -> Text -> Either DuressError (PhraseCheck, PhraseRecord, Maybe [Text])
checkPhraseWords record@PhraseRecord {phraseSalt, clearPhrases, duressPhrase} msg = do
  let ws = take maxScannedWords $ normalizeWords msg
      lens = nub $ phraseWords duressPhrase : map phraseWords clearPhrases
  windows <- mapM (\n -> mapM (hashWindow n) (windowsOf n ws)) lens
  let hashes = concat windows
      match PhraseHash {phraseWords = n, phraseHash = h} = (\(_, _, w) -> w) <$> find (\(n', h', _) -> n == n' && constEq h h') hashes
  pure $
    if isJust (match duressPhrase)
      then (PCDuress, record, Nothing)
      else case mapMaybe match clearPhrases of
        w : _ -> (PCClear, record, Just w)
        [] -> (PCNotFound, record, Nothing)
  where
    hashWindow n w = (n,,w) <$> argon2 phraseSalt (T.unwords w)
    windowsOf n ws = [take n (drop i ws) | i <- [0 .. length ws - n]]

-- | Replaces the first run of the given normalised words in a message with a mark, so that the
-- stored message does not keep a clear phrase that unlocks the chat again.
maskPhraseWords :: [Text] -> Text -> Text
maskPhraseWords ws msg = case findIndex matches (tails wordIxs) of
  Just i -> T.concat [if j `elem` take n (drop i wordIxs) then "\8226\8226\8226" else c | (j, c) <- zip [0 ..] chunks]
  Nothing -> msg
  where
    n = length ws
    chunks = T.groupBy (\a b -> isAlphaNum a == isAlphaNum b) $ TN.normalize TN.NFKC msg
    wordIxs = [j | (j, c) <- zip [0 :: Int ..] chunks, maybe False (isAlphaNum . fst) (T.uncons c)]
    matches ixs = length ixs >= n && map (T.toLower . (chunks !!)) (take n ixs) == ws

-- | Run on the peer's device when the first message of a session arrives with the wrapped keys.
-- Every outcome returns a key of the same length, so the owner's device behaves the same way.
answerUnlock :: DuressKeyPair -> PhraseRecord -> WrappedVaultKeys -> Text -> Either DuressError UnlockAnswer
answerUnlock kp record wrapped msg = do
  VaultKeys {realKey, decoyKey} <- unwrapVaultKeys kp wrapped
  (phraseCheck, remainingPhrases, clearWords) <- checkPhraseWords record msg
  let clear = phraseCheck == PCClear
  pure
    UnlockAnswer
      { returnedKey = if clear then realKey else decoyKey,
        phraseCheck,
        duressAlert = not clear,
        remainingPhrases,
        clearWords
      }

aeadSeal :: ScrubbedBytes -> ByteString -> ByteString -> ByteString -> Either DuressError ByteString
aeadSeal key nonceBs ad plain = do
  st <- aeadInit key nonceBs ad
  let (ct, st') = CP.encrypt plain st
  pure $ ct <> BA.convert (CP.finalize st')

-- | Left for a malformed key or nonce, Right Nothing for a failed authentication.
aeadOpen :: ScrubbedBytes -> ByteString -> ByteString -> ByteString -> Either DuressError (Maybe ByteString)
aeadOpen key nonceBs ad blob
  | B.length blob < tagLen = pure Nothing
  | otherwise = do
      st <- aeadInit key nonceBs ad
      let (ct, tag) = B.splitAt (B.length blob - tagLen) blob
          (plain, st') = CP.decrypt ct st
          Poly1305.Auth expected = CP.finalize st'
      pure $ if constEq expected tag then Just plain else Nothing

aeadInit :: ScrubbedBytes -> ByteString -> ByteString -> Either DuressError CP.State
aeadInit key nonceBs ad = do
  nonce <- cryptoE (CP.nonce12 nonceBs) :: Either DuressError Nonce
  st <- cryptoE $ CP.initialize key nonce
  pure $ CP.finalizeAAD $ CP.appendAAD ad st

cryptoE :: CryptoFailable a -> Either DuressError a
cryptoE = either (Left . DECrypto . show) Right . eitherCryptoError
