{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}

module DuressTests where

import qualified Data.ByteString as B
import Data.Either (isLeft)
import Data.Text (Text)
import Data.Char (isAlpha)
import Data.List (nub, sort)
import qualified Data.Text as T
import Data.Time.Clock (NominalDiffTime, UTCTime, addUTCTime, diffUTCTime, getCurrentTime)
import Simplex.Chat.Duress
import Simplex.Chat.Duress.Decoy
import Test.Hspec

duressTests :: Spec
duressTests = do
  describe "phrase setup" $ do
    it "rejects short, long and repeated phrases" $ do
      newPhraseRecord ["hi"] "blue whale bay" `shouldReturnLeft` DEPhraseTooShort
      newPhraseRecord ["one two three four five"] "blue whale bay" `shouldReturnLeft` DEPhraseTooLong
      newPhraseRecord ["Blue whale, bay!"] "blue whale bay" `shouldReturnLeft` DEPhrasesNotDistinct
      newPhraseRecord [] "blue whale bay" `shouldReturnLeft` DENoClearPhrases
      newPhraseRecord (replicate 6 "green tea pot") "blue whale bay" `shouldReturnLeft` DETooManyClearPhrases
  describe "phrase check" $ do
    it "finds a clear phrase woven into ordinary text, and it can be used again" $ do
      record <- phrases
      Right (PCClear, record') <- pure $ checkPhrase record "Hey! Fancy the orange kettle tonight?"
      length (clearPhrases record') `shouldBe` 2
      fst <$> checkPhrase record' "fancy the orange kettle tonight" `shouldBe` Right PCClear
      fst <$> checkPhrase record' "SILVER  canoe, later?" `shouldBe` Right PCClear
    it "matches a phrase whatever the keyboard's Unicode form" $ do
      Right record <- newPhraseRecord ["caf\233 au lait"] "blue whale bay"
      fst <$> checkPhrase record "cafe\769 au lait?" `shouldBe` Right PCClear
    it "finds the duress phrase, and it wins over a clear phrase" $ do
      record <- phrases
      fst <$> checkPhrase record "running late, blue whale bay" `shouldBe` Right PCDuress
      fst <$> checkPhrase record "orange kettle and blue whale bay" `shouldBe` Right PCDuress
    it "reports no phrase for ordinary text" $ do
      record <- phrases
      fst <$> checkPhrase record "orange is a nice kettle colour" `shouldBe` Right PCNotFound
  describe "session unlock" $ do
    it "returns the real key for a clear phrase" $ do
      (kp, record, keys, wrapped) <- lockedChat
      Right UnlockAnswer {returnedKey, phraseCheck, duressAlert} <- pure $ answerUnlock kp record wrapped "silver canoe at 6?"
      returnedKey `shouldBe` realKey keys
      phraseCheck `shouldBe` PCClear
      duressAlert `shouldBe` False
    it "returns the decoy key and alerts the peer for the duress phrase, a wrong phrase or none" $ do
      (kp, record, keys, wrapped) <- lockedChat
      let decoyFor :: Text -> IO ()
          decoyFor msg = do
            Right UnlockAnswer {returnedKey, duressAlert} <- pure $ answerUnlock kp record wrapped msg
            returnedKey `shouldBe` decoyKey keys
            duressAlert `shouldBe` True
      decoyFor "blue whale bay, how are you"
      decoyFor "silver canoes"
      decoyFor ""
    it "refuses a contact key that gives a known shared secret" $ do
      keys <- newVaultKeys
      r <- wrapVaultKeys (B.replicate 32 0) keys
      r `shouldBe` Left DEBadPublicKey
    it "gives the words of a clear phrase, masked in the stored message" $ do
      (kp, record, _, wrapped) <- lockedChat
      Right UnlockAnswer {clearWords} <- pure $ answerUnlock kp record wrapped "Hey, Silver  canoe at 6?"
      clearWords `shouldBe` Just ["silver", "canoe"]
      maskPhraseWords ["silver", "canoe"] "Hey, Silver  canoe at 6?" `shouldBe` "Hey, \8226\8226\8226  \8226\8226\8226 at 6?"
      maskPhraseWords ["silver", "canoe"] "silver at 6" `shouldBe` "silver at 6"
      Right UnlockAnswer {clearWords = duressWords} <- pure $ answerUnlock kp record wrapped "blue whale bay"
      duressWords `shouldBe` Nothing
    it "does not unlock with another peer's key" $ do
      (_, record, _, wrapped) <- lockedChat
      other <- newDuressKeyPair
      isLeft (answerUnlock other record wrapped "silver canoe") `shouldBe` True
  describe "decoy history" $ do
    it "is the same for a seed, and different for another seed" $ do
      now <- getCurrentTime
      let since = addUTCTime (-14 * 86400) now
          gen seed = map decoyText $ generateDecoy (B.replicate decoySeedLen seed) [] since now 40
      gen 1 `shouldBe` gen 1
      length (gen 1) >= 40 `shouldBe` True
      length (filter (`elem` gen 2) (gen 1)) * 3 < length (gen 1) `shouldBe` True
    it "falls between the start and now, in order, without repeated lines, on the chat's days" $ do
      now <- getCurrentTime
      let since = addUTCTime (-30 * 86400) now
          realTimes = [addUTCTime (-86400 * fromIntegral d) now | d <- [2, 5, 9 :: Int]]
          ls = generateDecoy (B.replicate decoySeedLen 3) realTimes since now 60
          ts = map decoyTs ls
          key = T.filter isAlpha . T.toLower . decoyText
      all (\t -> t >= since && t < now) ts `shouldBe` True
      ts `shouldBe` sort ts
      length (nub $ map key ls) `shouldBe` length ls
      all (\t -> any (\r -> abs (realToFrac (t `diffTime` r) :: Double) < 24 * 3600) realTimes) ts `shouldBe` True
      any decoySent ls && not (all decoySent ls) `shouldBe` True
    it "is mirrored for the contact" $ do
      now <- getCurrentTime
      let ls = generateDecoy (B.replicate decoySeedLen 5) [] (addUTCTime (-7 * 86400) now) now 20
      map decoySent (mirrorDecoy ls) `shouldBe` map (not . decoySent) ls
      map decoyText (mirrorDecoy ls) `shouldBe` map decoyText ls
    it "is shared sealed under the decoy key, which only the duress answer returns" $ do
      (kp, record, keys, wrapped) <- lockedChat
      Right copy <- sealDecoyCopy (decoyKey keys) "decoy lines"
      openDecoyCopy (realKey keys) copy `shouldBe` Nothing
      Right UnlockAnswer {returnedKey} <- pure $ answerUnlock kp record wrapped "blue whale bay"
      openDecoyCopy returnedKey copy `shouldBe` Just "decoy lines"
      Right UnlockAnswer {returnedKey = clearKey} <- pure $ answerUnlock kp record wrapped "silver canoe"
      openDecoyCopy clearKey copy `shouldBe` Nothing
    it "is empty for a seed of the wrong length" $ do
      now <- getCurrentTime
      generateDecoy "short" [] now now 10 `shouldBe` []
  describe "vaults" $ do
    it "seals both vaults to the same size, and each key opens only its own vault" $ do
      keys <- newVaultKeys
      Right vaults@SealedVaults {vaultA, vaultB} <- sealVaults keys "real history, quite a bit longer than the decoy" "decoy"
      B.length vaultA `shouldBe` B.length vaultB
      openVault (realKey keys) vaults `shouldBe` Just "real history, quite a bit longer than the decoy"
      openVault (decoyKey keys) vaults `shouldBe` Just "decoy"
      other <- newVaultKeys
      openVault (realKey other) vaults `shouldBe` Nothing
    it "re-seals only the vault the session key opens, and both vaults keep one fixed size" $ do
      keys <- newVaultKeys
      Right vaults <- sealVaults keys "real" "decoy"
      Right vaults'@SealedVaults {vaultA, vaultB} <- resealVault (realKey keys) (B.replicate 10000 65) vaults
      B.length vaultA `shouldBe` B.length vaultB
      B.length vaultA `shouldBe` B.length (vaultA' vaults)
      openVault (realKey keys) vaults' `shouldBe` Just (B.replicate 10000 65)
      openVault (decoyKey keys) vaults' `shouldBe` Just "decoy"
      Right vaults'' <- resealVault (decoyKey keys) "decoy, later" vaults'
      openVault (decoyKey keys) vaults'' `shouldBe` Just "decoy, later"
      openVault (realKey keys) vaults'' `shouldBe` Just (B.replicate 10000 65)
      other <- newVaultKeys
      Left e <- resealVault (realKey other) "x" vaults''
      e `shouldBe` DEVaultKeyMismatch
    it "refuses content larger than a vault" $ do
      keys <- newVaultKeys
      r <- sealVaults keys (B.replicate (maxVaultContent + 1) 65) "decoy"
      r `shouldBe` Left DEVaultFull
      Right vaults <- sealVaults keys (B.replicate maxVaultContent 65) "decoy"
      openVault (realKey keys) vaults `shouldBe` Just (B.replicate maxVaultContent 65)
    it "opens the vault matching the key the peer returned" $ do
      (kp, record, keys, wrapped) <- lockedChat
      Right vaults <- sealVaults keys "real" "decoy"
      Right UnlockAnswer {returnedKey} <- pure $ answerUnlock kp record wrapped "blue whale bay"
      Just k <- pure $ vaultKeyFromBytes $ vaultKeyBytes returnedKey
      openVault k vaults `shouldBe` Just "decoy"
  where
    phrases = do
      Right record <- newPhraseRecord ["orange kettle", "silver canoe"] "blue whale bay"
      pure record
    lockedChat = do
      kp <- newDuressKeyPair
      record <- phrases
      keys <- newVaultKeys
      Right wrapped <- wrapVaultKeys (duressPublicKey kp) keys
      pure (kp, record, keys, wrapped)

diffTime :: UTCTime -> UTCTime -> NominalDiffTime
diffTime = diffUTCTime

vaultA' :: SealedVaults -> B.ByteString
vaultA' SealedVaults {vaultA} = vaultA

shouldReturnLeft :: (Show a, Show e, Eq e) => IO (Either e a) -> e -> Expectation
shouldReturnLeft action e = action >>= \case
  Left e' -> e' `shouldBe` e
  Right r -> expectationFailure $ "expected Left, got " <> show r
