{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TupleSections #-}

-- | Decoy history for the duress vault: everyday small talk, generated on the device from a random
-- seed of the chat, so that no two chats share a decoy. A grammar of short templates is expanded
-- with per-chat choices of writing style for each side, and lines repeated within a chat are
-- dropped. The grammar ships with the app, so an adversary who knows the app can learn to
-- recognise its output; apps that have an on-device language model pass their own lines instead.
module Simplex.Chat.Duress.Decoy
  ( DecoyLine (..),
    decoySeedLen,
    generateDecoy,
    placeDecoyLines,
    mirrorDecoy,
  )
where

import Crypto.Error (CryptoFailable (..))
import Crypto.Random (ChaChaDRG, MonadPseudoRandom, drgNewSeed, getRandomBytes, seedFromBinary, withDRG)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.Char (isAlpha, toLower)
import Data.List (sort)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Aeson.TH as JQ
import Data.Time.Clock (NominalDiffTime, UTCTime, addUTCTime, diffUTCTime)
import Simplex.Messaging.Parsers (defaultJSON)

data DecoyLine = DecoyLine
  { decoySent :: Bool,
    decoyText :: Text,
    decoyTs :: UTCTime
  }
  deriving (Eq, Show)

$(JQ.deriveJSON defaultJSON ''DecoyLine)

-- | The same lines as the other side of the chat sees them.
mirrorDecoy :: [DecoyLine] -> [DecoyLine]
mirrorDecoy = map $ \l@DecoyLine {decoySent} -> l {decoySent = not decoySent}

type R = MonadPseudoRandom ChaChaDRG

decoySeedLen :: Int
decoySeedLen = 40

-- | Generates about @count@ lines of small talk between @since@ and @now@, in exchanges whose start
-- times follow the given times of the real chat (so the decoy is active when the chat is), or spread
-- evenly when the chat has none. Returns nothing for a seed of the wrong length.
generateDecoy :: ByteString -> [UTCTime] -> UTCTime -> UTCTime -> Int -> [DecoyLine]
generateDecoy seed realTimes since now count = case seedFromBinary seed of
  CryptoFailed _ -> []
  CryptoPassed s -> fst $ withDRG (drgNewSeed s) $ do
    styles <- (,) <$> newStyle <*> newStyle
    exchanges <- conversation styles (8 * count) count S.empty []
    placeDecoyLines realTimes since now exchanges

-- | Places exchanges of (sent, text) lines in time: an exchange starts near a time of the real chat,
-- after the previous exchange ends, and its lines follow one another by a few minutes.
-- Exchanges that would end after @now@ are dropped.
placeDecoyLines :: [UTCTime] -> UTCTime -> UTCTime -> [[(Bool, Text)]] -> R [DecoyLine]
placeDecoyLines realTimes since now exchanges = do
  starts <- mapM (const startTime) exchanges
  go since (zip (sort starts) exchanges)
  where
    span' = max 3600 (diffUTCTime now since)
    startTime = case realTimes of
      [] -> (\f -> addUTCTime (f * (span' - 3600)) since) <$> unitR
      ts -> do
        t <- pickR ts
        jitter <- unitR
        pure $ clampTime $ addUTCTime ((jitter - 0.5) * 3 * 3600) t
    clampTime t
      | t < since = since
      | t > addUTCTime (-3600) now = addUTCTime (-3600) now
      | otherwise = t
    go _ [] = pure []
    go prevEnd ((start, ls) : rest) = do
      pause <- unitR
      placed <- placeLines (max start $ addUTCTime (600 + pause * 3600) prevEnd) ls
      case reverse placed of
        DecoyLine {decoyTs = end} : _ | end < now -> (placed <>) <$> go end rest
        _ -> pure []
    placeLines _ [] = pure []
    placeLines t ((sent, text) : rest) = do
      gap <- unitR
      let t' = addUTCTime (20 + gap * 600) t
      (DecoyLine {decoySent = sent, decoyText = text, decoyTs = t'} :) <$> placeLines t' rest

-- | Exchanges until @n@ new lines, giving up after @tries@ exchanges.
conversation :: (Style, Style) -> Int -> Int -> S.Set Text -> [[(Bool, Text)]] -> R [[(Bool, Text)]]
conversation styles tries n seen acc
  | n <= 0 || tries <= 0 = pure $ reverse acc
  | otherwise = do
      ex <- exchange styles
      let (new, seen') = dedup seen ex
      if length new < 2
        then conversation styles (tries - 1) n seen' acc
        else conversation styles (tries - 1) (n - length new) seen' (new : acc)

dedup :: S.Set Text -> [(Bool, Text)] -> ([(Bool, Text)], S.Set Text)
dedup seen [] = ([], seen)
dedup seen (l@(_, t) : ls)
  | S.member k seen = dedup seen ls
  | otherwise = let (ls', seen') = dedup (S.insert k seen) ls in (l : ls', seen')
  where
    k = lineKey t

-- | Lines that differ only in case, punctuation or a sign-off count as repeats.
lineKey :: Text -> Text
lineKey = T.filter isAlpha . T.toLower

-- | One exchange: an opener and replies, from either side, on one topic. A slot such as a time or a
-- dish keeps its first choice through the exchange, so replies agree with the opener.
exchange :: (Style, Style) -> R [(Bool, Text)]
exchange (mine, theirs) = do
  topic <- pickR topics
  firstSent <- boolR
  replies <- intR 1 4
  let speakers = take (replies + 1) $ cycle [firstSent, not firstSent]
      slots = ("open_" <> topic) : map (\i -> if i == (1 :: Int) then "reply_" <> topic else "follow") [1 .. replies]
  texts <- expandAll M.empty slots
  mapM (\(sent, text) -> (sent,) <$> styled (if sent then mine else theirs) text) (zip speakers texts)
  where
    expandAll _ [] = pure []
    expandAll bound (slot : rest) = do
      (t, bound') <- expand bound slot
      (t :) <$> expandAll bound' rest

data Style = Style
  { lowercase :: Bool,
    dropFinalStop :: Bool,
    laugh :: Text,
    sign :: Text
  }

newStyle :: R Style
newStyle = Style <$> boolR <*> boolR <*> pickR ["haha", "ha", "lol", "hah", "hehe"] <*> pickR ["", "", " x", " :)", " !"]

styled :: Style -> Text -> R Text
styled Style {lowercase, dropFinalStop, laugh, sign} t = do
  addLaugh <- (< 0.08) <$> unitR
  addSign <- (< 0.15) <$> unitR
  let t1 = T.replace "{laugh}" laugh t
      t2 = if lowercase then T.map toLower t1 else t1
      t3 = if dropFinalStop then fromMaybe t2 (T.stripSuffix "." t2) else t2
      t4 = if addLaugh && not (laugh `T.isInfixOf` t3) then t3 <> " " <> laugh else t3
  pure $ if addSign then t4 <> sign else t4

-- | Expands {slot} references from the grammar, choosing one alternative at each step.
-- Slots in boundSlots keep their first choice; "when2" is a second, unbound time.
expand :: M.Map Text Text -> Text -> R (Text, M.Map Text Text)
expand bound slot = case M.lookup slot bound of
  Just t -> pure (t, bound)
  Nothing -> case M.lookup (if slot == "when2" then "when" else slot) grammar of
    Nothing -> pure (slot, bound)
    Just alts -> do
      (t, bound') <- pickR alts >>= fill bound
      pure (t, if S.member slot boundSlots then M.insert slot t bound' else bound')
  where
    fill b t = case T.breakOn "{" t of
      (before, rest)
        | T.null rest -> pure (before, b)
        | otherwise -> do
            let (name, after) = T.breakOn "}" (T.drop 1 rest)
            (x, b') <- if name == "laugh" then pure ("{laugh}", b) else expand b name
            (y, b'') <- fill b' (T.drop 1 after)
            pure (before <> x <> y, b'')

boundSlots :: S.Set Text
boundSlots = S.fromList ["when", "food", "weather", "thing", "show", "weekendthing"]

topics :: [Text]
topics = ["plans", "food", "weather", "day", "errand", "weekend", "show", "tired", "coffee", "home"]

grammar :: M.Map Text [Text]
grammar =
  M.fromList
    [ ("hi", ["hey", "hi", "hiya", "morning", "hey you", "yo", "heya", "evening"]),
      ("ok", ["ok", "okay", "sure", "sounds good", "cool", "alright", "yep", "fine by me", "works for me", "perfect"]),
      ("when", ["later", "tonight", "tomorrow", "this afternoon", "after work", "on the weekend", "in a bit", "around 6", "around 7", "after lunch", "first thing tomorrow"]),
      ("feel", ["good", "not bad", "pretty good", "a bit tired", "okay", "flat out", "all good", "meh", "better than yesterday"]),
      ("food", ["pasta", "a curry", "pizza", "tacos", "a stir fry", "soup", "leftovers", "toast", "a salad", "noodles", "a burger", "fish and chips", "dumplings"]),
      ("weather", ["freezing", "so hot", "pouring", "really windy", "nice out", "grey and gross", "humid", "perfect", "cold this morning"]),
      ("thing", ["milk", "bread", "bin bags", "coffee", "batteries", "eggs", "dish soap", "the charger", "my keys", "that parcel", "toilet paper"]),
      ("show", ["that new series", "the doco", "the cooking show", "the next episode", "the finale", "a movie", "that crime thing", "the one you mentioned"]),
      ("weekendthing", ["a walk", "the markets", "a lazy one", "cleaning", "catching up on sleep", "a drive", "brunch", "the gym", "a movie"]),
      ("open_plans", ["{hi}, still on for {when}?", "are we still doing {when}?", "what time {when}?", "{hi} are you free {when}?", "can we push it to {when}?", "{hi}, keen for {when}?"]),
      ("reply_plans", ["{ok}", "yep, {when} works", "{ok}, see you then", "might be a bit late but yes", "yeah {ok}", "can we do {when2} instead?"]),
      ("open_food", ["what are we doing for dinner?", "thinking {food} tonight", "do you want {food}?", "craving {food}", "I'm starving"]),
      ("reply_food", ["{food} sounds good", "yes please", "had that yesterday {laugh}", "{ok}, I'll grab stuff for it", "anything is fine", "or we could get takeaway"]),
      ("open_weather", ["it's {weather} today", "{hi}, it's {weather} out", "did you see the weather? {weather}", "ugh it's {weather}"]),
      ("reply_weather", ["I know right", "same here", "take a jacket", "{weather} is right", "{laugh} classic", "supposed to be better {when}", "it's {weather} here too"]),
      ("open_day", ["how's your day?", "{hi}, how's it going?", "how was work?", "{hi} how are you?", "how did it go today?"]),
      ("reply_day", ["{feel}, you?", "{feel} thanks", "long day {laugh}", "{feel}, nothing exciting", "busy but {feel}"]),
      ("open_errand", ["can you grab {thing} on the way?", "we're out of {thing}", "did you get {thing}?", "remind me to get {thing}", "{hi}, need {thing}?"]),
      ("reply_errand", ["{ok}", "will do", "yep got it", "forgot, sorry, will get it {when2}", "already got some", "{ok}, anything else?"]),
      ("open_weekend", ["what are you up to on the weekend?", "any plans for the weekend?", "thinking {weekendthing} on saturday", "{hi}, keen for {weekendthing}?"]),
      ("reply_weekend", ["probably {weekendthing}", "not much, {weekendthing} maybe", "{ok} let's do it", "sounds nice", "depends on the weather {laugh}"]),
      ("open_show", ["did you watch {show}?", "started {show}", "no spoilers but {show} was good", "what should we watch {when}?"]),
      ("reply_show", ["not yet!", "yes, so good", "keen to watch it {when2}", "which one?", "fell asleep halfway {laugh}"]),
      ("open_tired", ["so tired today", "need a nap", "didn't sleep well", "early night for me"]),
      ("reply_tired", ["same", "get some rest", "early night then", "coffee time {laugh}", "hope you sleep better"]),
      ("open_coffee", ["coffee?", "need coffee", "want a coffee {when}?", "{hi}, coffee {when}?"]),
      ("reply_coffee", ["always", "yes please", "{ok}", "had two already {laugh}", "maybe {when2}"]),
      ("open_home", ["home yet?", "on my way home", "running a bit late", "just got home", "leaving now"]),
      ("reply_home", ["{ok}", "see you soon", "no rush", "drive safe", "{ok}, I'll put the kettle on"]),
      ("follow", ["{ok}", "{laugh}", "yeah", "true", "good", "haha true", "fair enough", "{ok} then", "same", "see you {when}", "thanks", "no worries", "will do"])
    ]

pickR :: [a] -> R a
pickR xs = (\i -> xs !! (i `mod` length xs)) <$> wordR

intR :: Int -> Int -> R Int
intR lo hi = (\i -> lo + i `mod` (hi - lo + 1)) <$> wordR

boolR :: R Bool
boolR = even <$> wordR

unitR :: R NominalDiffTime
unitR = (\i -> fromIntegral i / 4294967296) <$> wordR

wordR :: R Int
wordR = B.foldl' (\acc w -> (acc `shiftL` 8) .|. fromIntegral w) 0 <$> (getRandomBytes 4 :: R ByteString)
