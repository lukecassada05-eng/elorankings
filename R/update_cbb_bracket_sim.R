# ================================================================
# R/update_cbb_bracket_sim.R  —  CBB Bracket Sim (server-side Monte Carlo)
#
# Runs AFTER update_cbb.R in the same job (needs this season's
# CBB_Elo_<yr>.csv). Only ever touches the CURRENT (active, in-progress)
# season, and only while "projecting the field" is a meaningful question
# at all — checked against the ACTUAL DATA each run, not a fixed calendar
# window (see "ACTIVE-SEASON CHECK" below): the season needs to have
# started in earnest (real games on the board, not just a handful), and
# the real field can't already be decided (most conference tournaments
# already producing a confirmed champion means Selection Sunday is
# imminent or past, so there's nothing left to hypothetically project).
# Outside that window this is a clean no-op that leaves the last
# published JSON in place.
#
# ACTIVE-SEASON CHECK — data-driven, not calendar-based: an earlier
# version of this gate used fixed dates (roughly Dec 1 - Mar 10), the
# same style as R/update_cfb_playoff.R's CCG_WEEK_START cutoff. That's
# fine for CFB, where the regular season reliably runs Aug-Nov every
# year — but hand-picked dates can simply be wrong for a given CBB season
# (games starting later than usual, a Selection Sunday that lands outside
# the assumed window) and stay wrong silently until someone notices. This
# checks the season's own data instead, every run: see the "STARTED" and
# "UNFINISHED" checks further down, right after this season's CSV loads.
#
# What it does, mirroring update_cfb_playoff.R's architecture one-for-one
# where the two sports' selection processes actually match, and departing
# from it (documented inline) where they don't:
#   1. Reads this season's current Elo/Resume Score from CBB_Elo_<yr>.csv.
#   2. Fetches the remaining REGULAR-SEASON schedule from ESPN (games not
#      yet completed, through the day before conference-tournament week —
#      conference TOURNAMENT games are never fetched from ESPN; this
#      script determines each conference's auto bid itself by simulating
#      a single-elimination conference tournament, same spirit as the CFB
#      sim determining CCG participants from simulated standings).
#   3. Runs N_TRIALS Monte Carlo trials: each remaining regular-season
#      game's winner is drawn from the frozen (never-updated) Elo win-
#      probability formula — exactly like the CFB sim and the Predictor
#      tab's game probabilities. Each trial also simulates every eligible
#      conference's own tournament as a seeded single-elimination bracket
#      (see "CONFERENCE TOURNAMENT MODEL" below for exactly how, and what
#      it does and doesn't capture about the real thing).
#   4. Builds the resulting at-large field + 1-16 seed lines using the
#      SAME selection/seeding algorithm the Bracketology tab itself uses
#      client-side (renderBracketology() in docs/js/sport-page.js) — auto
#      bids first, at-large by Resume Score, First Four slotting — ported
#      to R here so the probabilistic output can never structurally
#      disagree with the deterministic "if the season ended today" bracket
#      shown elsewhere on the same tab.
#   5. Publishes, per "bracket-relevant" team (see SCOPE below): auto-bid/
#      at-large/missed percentages, a seed-range distribution, a "what
#      needs to happen" win/loss scenario table, and "what would help"
#      rooting-interest games — to CBB_BracketSim_<yr>.json.
#
# SCOPE — why only some teams get published:
# CBB has ~360 Division I teams across ~32 conferences and, especially
# early in conference play, thousands of remaining regular-season games —
# simulating EVERY team's remaining schedule in full is still necessary
# for correctness (a mid-major upset run through its own conference
# tournament can absolutely steal an at-large bid from a team we DO care
# about), so that part always runs for the complete D-I universe below.
# But generating the expensive per-team detail (seed distribution,
# scenario buckets, rooting-interest conditional probabilities) for all
# ~360 teams would multiply this job's runtime for ~260 teams with no
# realistic path to the field and that nobody would look up. So detailed
# output is published only for BRACKET_RELEVANT_N teams — the top teams
# by current Resume Score — which in practice comfortably covers every
# auto-bid contender, every at-large team, the entire bubble, and
# "Missed the Bracket" territory. A team that doesn't appear in the JSON
# either has its own conference's auto bid locked up with no realistic
# at-large path either way, or has no realistic path to the field at all.
#
# CONFERENCE TOURNAMENT MODEL — a deliberate simplification:
# The real selection committee's auto bid goes to each conference's
# TOURNAMENT champion, seeded by that conference's own regular-season
# standings (conference-game record only, with that conference's own
# tiebreakers) — but this pipeline has no stored conference-only game log
# to reconstruct that record from (update_cbb.R writes one aggregated
# CSV per season, not a game-by-game file the way update_cfb.R's
# CFB_Games_<yr>.csv does), and re-fetching the entire season's day-by-
# day schedule just to rebuild it would be far too slow to run every 2
# hours. So each trial seeds a conference's own tournament by that
# conference's teams' simulated end-of-regular-season Resume Score
# (overall, not conference-only) instead, then simulates a standard
# single-elimination bracket (real NCAA-style seed order — see
# seed_order() below — with byes for a non-power-of-2 field) at a neutral
# site, each round's winner drawn from the same frozen-Elo formula as
# every other simulated game here. This gets the genuinely important
# part right — a true Monte Carlo chance for a mid-pack conference team
# to run the table and steal the auto bid, round by round — while
# approximating the part this pipeline can't reproduce exactly (the real
# bracket's seeding and bye structure, which vary conference to
# conference and aren't modeled here beyond the generic seed_order()
# shape).
#
# ROOTING INTEREST — ranked by average seed spots gained, not field-chance
# swing: for a team that's a reasonably safe bet to make the field
# already, "would this game move the needle on making the field at all"
# is the wrong question — what actually matters to them is seeding (a 2
# line instead of a 3), so each candidate game is scored by how many seed
# lines, on average across the trials where this team is in the field
# either way, that result is worth. Only covers remaining REGULAR-SEASON
# games (not projected conference-tournament matchups): unlike the CFB
# sim's CCG, which is a single two-team game that can become "locked in"
# once both participants are decided, a conference tournament is a
# multi-round bracket with no single fixed matchup to condition on in the
# same way. Extending this to projected tournament games is a plausible
# future enhancement, not attempted here.
# ================================================================
suppressPackageStartupMessages({
  library(readr); library(httr); library(jsonlite)
})

today          <- Sys.Date()
CURRENT_SEASON <- as.integer(format(today, "%Y")) +
                  (if (as.integer(format(today, "%m")) >= 7) 1L else 0L)
OUT_DIR <- "docs/CBB/data"
dir.create(OUT_DIR, showWarnings = FALSE, recursive = TRUE)

N_TRIALS <- 4000  # see "why only 4000" note below (CFB's sim runs 100k —
                   # CBB's much larger remaining-game count and per-trial
                   # conference-tournament simulation cost more per trial,
                   # so this starts conservative for a 2-hour cadence job;
                   # tune upward once a real run's logged elapsed time
                   # shows there's headroom).
HCA <- 90  # must match CFG.hca for CBB in docs/js/sport-page.js's cfgMap

# ── Resume Score formula constants — MUST match R/update_cbb.R exactly ──
# (see that file's own comment block for the full rationale). Duplicated
# here rather than sourced from update_cbb.R because sourcing that file
# would re-run its entire (slow) ESPN fetch as a side effect — if these
# three constants ever change there, change them here too.
WIN_BASE     <- 900
LOSS_BASE    <- 3000
LOSS_DIVISOR <- 2

# ── Team-name aliases — MUST stay in sync with CBB_NAME_ALIASES in
# R/update_cbb.R (same reasoning: ESPN's live API returns current
# branding even for an old query, so a handful of teams need remapping
# back to this site's canonical name). Duplicated for the same
# don't-re-run-the-whole-fetch reason as the constants above.
CBB_NAME_ALIASES <- c(
  "East Texas A&M" = "E Texas A&M",
  "LSU N Orleans"  = "New Orleans",
  "S Indiana"      = "So Indiana",
  "St Thomas"      = "St Thomas (MN)"
)

REG_SEASON_END <- as.Date(paste0(CURRENT_SEASON, "-02-24"))  # day before conf tourney week —
                                                              # bounds the ESPN remaining-schedule
                                                              # fetch below; not a season-active gate.

message("CBB Bracket Sim — season ", CURRENT_SEASON)

# ── Load this run's already-computed current-season data ───────────
elo_csv_path <- file.path(OUT_DIR, paste0("CBB_Elo_", CURRENT_SEASON, ".csv"))
if (!file.exists(elo_csv_path)) {
  message("  No CBB_Elo_", CURRENT_SEASON, ".csv yet — nothing to simulate. Exiting cleanly.")
  quit(save = "no", status = 0)
}
teams_df <- tryCatch(read_csv(elo_csv_path, show_col_types = FALSE), error = function(e) NULL)
if (is.null(teams_df) || nrow(teams_df) < 50 || !("resume_score" %in% names(teams_df))) {
  message("  Season data too thin or missing resume_score (",
          if (is.null(teams_df)) 0 else nrow(teams_df), " teams) — skipping this run.")
  quit(save = "no", status = 0)
}
message("  Loaded ", nrow(teams_df), " teams.")

all_teams <- teams_df$team
NT <- length(all_teams)
elo0    <- setNames(teams_df$elo, teams_df$team); elo0[is.na(elo0)] <- 1500
conf0   <- setNames(teams_df$conference, teams_df$team)
resume0 <- setNames(teams_df$resume_score, teams_df$team); resume0[is.na(resume0)] <- 0
wins0   <- if ("wins" %in% names(teams_df))   setNames(teams_df$wins,   teams_df$team) else setNames(rep(NA_integer_, NT), all_teams)
losses0 <- if ("losses" %in% names(teams_df)) setNames(teams_df$losses, teams_df$team) else setNames(rep(NA_integer_, NT), all_teams)
games_played0 <- if ("games_played" %in% names(teams_df)) setNames(teams_df$games_played, teams_df$team) else setNames(rep(NA_integer_, NT), all_teams)
conf_champ0   <- if ("conf_champ"   %in% names(teams_df)) setNames(teams_df$conf_champ,   teams_df$team) else setNames(rep(NA, NT), all_teams)

# Reconstruct each team's pre-simulation resume "net" (the sign-preserving
# 4th-root in update_cbb.R's resume_score is a monotonic, invertible
# transform of the thing that's actually additive game to game — net
# itself, not resume_score — so every simulated game's contribution below
# adds directly onto net, and resume_score is only recomputed from net at
# the very end of each trial, exactly mirroring update_cbb.R's own
# construction). Small rounding error from resume_score's 4-decimal
# rounding is immaterial here (well under one hundredth of a point of
# Elo-equivalent signal).
net0 <- sign(resume0) * abs(resume0)^4

EXCLUDE <- c("NA","N/A","Unknown","Other D1","Independent","Ind","")
is76  <- CURRENT_SEASON >= 2027
TOTAL <- if (is76) 76L else 68L

conf_of_team <- ifelse(is.na(conf0) | conf0 %in% EXCLUDE, NA_character_, conf0)
eligible_teams <- all_teams[!is.na(conf_of_team)]

conf_teams <- split(eligible_teams, conf_of_team[eligible_teams])
conf_names_all      <- names(conf_teams)
conf_names_auto_bid  <- conf_names_all[lengths(conf_teams) >= 2]  # mirrors sport-page.js's `teams.length < 2` skip
message("  ", length(conf_names_auto_bid), " conferences eligible for an auto bid, ",
        length(eligible_teams), " teams total in the at-large/auto-bid universe.")

# ── Active-season check — data-driven, not calendar-based ────────────
# Whether this script's hypothetical "project the field" question is
# meaningful right now depends on the ACTUAL state of the season, not a
# fixed calendar window — a window built from hand-picked dates can be
# wrong in either direction (a season that starts its real games later
# than usual, a Selection Sunday that isn't on the date assumed), and
# silently stays wrong until someone notices. Checking the data this run
# already loaded instead means it's automatically right every season.
#
# STARTED: is there enough real signal yet to make a resume-based field
# projection meaningful at all? Early in the season (or if this file
# were ever read before the first games post), most teams have played
# only a handful of games (or none), and both Resume Score and the
# remaining-schedule simulation are mostly noise at that point. Using
# the median across ALL tracked teams (not just `eligible_teams`) keeps
# this robust to a few programs' openers being delayed.
MIN_GAMES_PLAYED <- 3
games_played_med <- median(games_played0, na.rm = TRUE)
if (is.na(games_played_med) || games_played_med < MIN_GAMES_PLAYED) {
  message("  Season ", CURRENT_SEASON, " hasn't started in earnest yet (median games played = ",
          round(games_played_med, 1), ", need >= ", MIN_GAMES_PLAYED, "). Skipping this run.")
  quit(save = "no", status = 0)
}

# UNFINISHED: has the real field basically already been decided? Each
# conference's `conf_champ` column (see R/update_cbb.R's own
# fetch_conf_champs()) only turns TRUE once ESPN confirms that
# conference's real tournament final has been played — so once most
# auto-bid conferences already have a confirmed champion, conference
# tournament week is essentially over, Selection Sunday is imminent or
# already past, and this script's hypothetical projection has nothing
# left to add. Using a high-but-not-literal-100% threshold (rather than
# requiring every single conference) tolerates one straggler conference
# whose own tournament runs a day later, or a transient ESPN-fetch miss
# for a single league, without either stopping prematurely in a close
# season or (the safer failure mode if this ever misfires) running a
# little past the real Selection Sunday for a few extra updates.
DECIDED_THRESHOLD <- 0.8
conf_decided <- vapply(conf_names_auto_bid, function(cf) {
  isTRUE(any(conf_champ0[conf_teams[[cf]]] %in% TRUE))
}, logical(1))
frac_decided <- if (length(conf_decided)) mean(conf_decided) else 0
if (frac_decided >= DECIDED_THRESHOLD) {
  message("  Season ", CURRENT_SEASON, "'s field looks essentially decided already (",
          round(frac_decided * 100), "% of auto-bid conferences have a confirmed champion). ",
          "Leaving the last published CBB_BracketSim_", CURRENT_SEASON, ".json in place.")
  quit(save = "no", status = 0)
}
message("  Season is active: median games played = ", round(games_played_med, 1),
        ", ", round(frac_decided * 100), "% of conferences decided so far.")

# ── Bracket-relevant candidates — see SCOPE note at top of file ───────
BRACKET_RELEVANT_N <- 150L
candidates <- eligible_teams[order(-resume0[eligible_teams])]
candidates <- head(candidates, min(BRACKET_RELEVANT_N, length(candidates)))
NC <- length(candidates)
message("  Publishing detailed output for ", NC, " bracket-relevant teams.")

# ── Fetch remaining regular-season schedule from ESPN ───────────────
# Mirrors update_cbb.R's own day-by-day ESPN scoreboard fetch (same
# endpoint, same groups=50 Division I filter) and update_cfb_playoff.R's
# parse_future_event()/fetch_future_date() pattern for keeping NOT-YET-
# COMPLETED games instead of completed ones.
`%||%` <- function(a, b) if (!is.null(a) && length(a) > 0 && !is.na(a[1])) a else b

parse_future_event <- function(ev) {
  tryCatch({
    comp <- ev$competitions[[1]]
    if (isTRUE(comp$status$type$completed)) return(NULL)
    st <- tolower(comp$status$type$name %||% "")
    if (grepl("postpon|cancel", st)) return(NULL)
    comps <- comp$competitors
    if (length(comps) != 2) return(NULL)
    hi <- which(sapply(comps, `[[`, "homeAway") == "home")
    ai <- which(sapply(comps, `[[`, "homeAway") == "away")
    if (!length(hi) || !length(ai)) return(NULL)
    hn <- comps[[hi]]$team$shortDisplayName
    an <- comps[[ai]]$team$shortDisplayName
    if (is.null(hn) || is.null(an) || !nchar(hn) || !nchar(an)) return(NULL)
    list(home = hn, away = an, neutral = isTRUE(comp$neutralSite))
  }, error = function(e) NULL)
}

fetch_future_date <- function(d) {
  ds <- gsub("-", "", d)
  resp <- tryCatch(
    GET("https://site.api.espn.com/apis/site/v2/sports/basketball/mens-college-basketball/scoreboard",
        query = list(dates = ds, groups = 50, limit = 500), timeout(30)),
    error = function(e) NULL)
  if (is.null(resp) || status_code(resp) != 200) return(NULL)
  dat <- tryCatch(fromJSON(rawToChar(resp$content), simplifyDataFrame = FALSE), error = function(e) NULL)
  if (is.null(dat) || length(dat$events) == 0) return(NULL)
  rows <- Filter(Negate(is.null), lapply(dat$events, parse_future_event))
  if (!length(rows)) return(NULL)
  data.frame(home = sapply(rows, `[[`, "home"), away = sapply(rows, `[[`, "away"),
             neutral = sapply(rows, `[[`, "neutral"), date = d, stringsAsFactors = FALSE)
}

future_dates <- function() {
  end <- REG_SEASON_END
  if (today >= end) return(as.Date(character(0)))
  seq(today + 1, end, by = "1 day")
}

fdates <- future_dates()
message("  Scanning ", length(fdates), " remaining regular-season dates...")
future_rows <- list()
for (d in as.character(fdates)) {
  res <- tryCatch(fetch_future_date(d), error = function(e) NULL)
  if (!is.null(res) && nrow(res) > 0) { future_rows <- c(future_rows, list(res)); Sys.sleep(0.1) } else Sys.sleep(0.02)
}
remaining_raw <- if (length(future_rows)) unique(do.call(rbind, future_rows)) else
  data.frame(home = character(0), away = character(0), neutral = logical(0), date = character(0))
message("  Found ", nrow(remaining_raw), " remaining scheduled games (pre-filter).")

resolve_to_canonical <- function(t) {
  t <- trimws(t)
  if (t %in% all_teams) return(t)
  if (t %in% names(CBB_NAME_ALIASES) && unname(CBB_NAME_ALIASES[t]) %in% all_teams) return(unname(CBB_NAME_ALIASES[t]))
  NA_character_
}

if (nrow(remaining_raw) > 0) {
  remaining_raw$home_c <- vapply(remaining_raw$home, resolve_to_canonical, character(1))
  remaining_raw$away_c <- vapply(remaining_raw$away, resolve_to_canonical, character(1))
  remaining <- remaining_raw[!is.na(remaining_raw$home_c) & !is.na(remaining_raw$away_c) &
                             remaining_raw$home_c != remaining_raw$away_c, ]
  remaining <- data.frame(home = remaining$home_c, away = remaining$away_c,
                           neutral = remaining$neutral, date = remaining$date, stringsAsFactors = FALSE)
  remaining <- remaining[!duplicated(remaining[c("home", "away")]), ]
} else {
  remaining <- data.frame(home = character(0), away = character(0), neutral = logical(0), date = character(0))
}
message("  ", nrow(remaining), " remaining games between tracked D-I teams.")

win_prob_home <- function(home, away, neutral) {
  hca <- if (isTRUE(neutral)) 0 else HCA
  1 / (1 + 10^((elo0[[away]] - (elo0[[home]] + hca)) / 400))
}
if (nrow(remaining) > 0) {
  remaining$p_home <- mapply(win_prob_home, remaining$home, remaining$away, remaining$neutral)
} else {
  remaining$p_home <- numeric(0)
}

team_n_remaining <- setNames(integer(NT), all_teams)
if (nrow(remaining) > 0) {
  tab <- table(c(remaining$home, remaining$away))
  team_n_remaining[names(tab)] <- as.integer(tab)
}
MAX_REM <- max(c(0L, team_n_remaining[candidates]))

# ── Standard single-elimination bracket seed order ───────────────────
# Recursive construction of the real tournament-style seed pairing
# (1v16, 8v9, 5v12, 4v13, 6v11, 3v14, 7v10, 2v15 for a 16-team bracket):
# order(1) = [1]; order(2k) = interleave each seed in order(k) with its
# "mirror" (2k+1-s). Used below for every conference's own synthetic
# tournament bracket (see CONFERENCE TOURNAMENT MODEL at top of file).
seed_order <- function(n) {
  if (n <= 1) return(1L)
  prev <- seed_order(n %/% 2L)
  as.integer(unlist(lapply(prev, function(s) c(s, n + 1L - s))))
}
# Precompute every pad size any real conference could need (CBB's
# largest conferences run ~16-18 teams, padded to the next power of 2).
SEED_ORDERS <- setNames(lapply(c(2L,4L,8L,16L,32L), seed_order), c("2","4","8","16","32"))
pad_size <- function(k) 2^ceiling(log2(max(1, k)))

# Simulates one conference's own single-elimination tournament. teams_ord
# must already be sorted best-to-worst (this trial's simulated end-of-
# regular-season seeding — see "CONFERENCE TOURNAMENT MODEL" at top).
# Returns the champion (that conference's auto bid) plus every game played
# along the way, as parallel winner/loser vectors, so the caller can add
# each game's Resume Score contribution for every team that played in it —
# not just the eventual champion.
simulate_conf_tourney <- function(teams_ord) {
  k <- length(teams_ord)
  if (k == 0) return(list(champion = NA_character_, winners = character(0), losers = character(0)))
  if (k == 1) return(list(champion = teams_ord[1], winners = character(0), losers = character(0)))
  pad <- pad_size(k)
  ord <- SEED_ORDERS[[as.character(pad)]]
  slots <- rep(NA_character_, pad)
  valid <- ord <= k
  slots[valid] <- teams_ord[ord[valid]]

  winners <- character(0); losers <- character(0)
  cur <- slots
  while (length(cur) > 1) {
    half <- length(cur) %/% 2L
    nxt <- character(half)
    for (i in seq_len(half)) {
      a <- cur[2L*i - 1L]; b <- cur[2L*i]
      if (is.na(a) && is.na(b)) { nxt[i] <- NA_character_; next }
      if (is.na(a)) { nxt[i] <- b; next }
      if (is.na(b)) { nxt[i] <- a; next }
      pa <- 1 / (1 + 10^((elo0[[b]] - elo0[[a]]) / 400))  # neutral site, no HCA
      w <- if (runif(1) < pa) a else b
      l <- if (identical(w, a)) b else a
      nxt[i] <- w
      winners <- c(winners, w); losers <- c(losers, l)
    }
    cur <- nxt
  }
  list(champion = cur[1], winners = winners, losers = losers)
}

# ── First Four / seed-line assignment — ported from renderBracketology()
# in docs/js/sport-page.js so the probabilistic output can never
# structurally disagree with that tab's own deterministic bracket. See
# that function's own comments for why this general slot/pairing approach
# (rather than a hardcoded 64/68/76-team shape) is correct for any total.
assign_seeds <- function(auto_teams, at_large_sorted_desc, rs) {
  games_needed    <- max(0L, TOTAL - 64L)
  auto_games_n    <- ceiling(games_needed / 2)
  atlarge_games_n <- games_needed - auto_games_n

  ff_auto <- if (auto_games_n > 0 && length(auto_teams) > 0) {
    head(auto_teams[order(rs[auto_teams])], min(auto_games_n * 2L, length(auto_teams)))
  } else character(0)
  ff_atlarge <- if (atlarge_games_n > 0 && length(at_large_sorted_desc) > 0) {
    tail(at_large_sorted_desc, min(atlarge_games_n * 2L, length(at_large_sorted_desc)))
  } else character(0)

  field <- c(auto_teams, at_large_sorted_desc)
  ff_set <- c(ff_auto, ff_atlarge)
  bye_teams <- setdiff(field, ff_set)

  pair_up_worst_first <- function(pool) {
    if (length(pool) < 2) return(list())
    ord <- pool[order(rs[pool])]  # ascending = worst first
    n_pairs <- length(ord) %/% 2L
    lapply(seq_len(n_pairs), function(i) c(ord[2L*i - 1L], ord[2L*i]))
  }
  ff_pairs <- c(pair_up_worst_first(ff_auto), pair_up_worst_first(ff_atlarge))

  slot_teams <- c(as.list(bye_teams), ff_pairs)
  slot_rep   <- vapply(slot_teams, function(ts) max(rs[ts]), numeric(1))
  ord_idx    <- order(-slot_rep)

  seeds <- setNames(integer(length(field)), field)
  for (i in seq_along(ord_idx)) {
    sd <- (i - 1L) %/% 4L + 1L
    for (tm in slot_teams[[ord_idx[i]]]) seeds[[tm]] <- sd
  }
  seeds
}

# ── Preallocated accumulators (candidates only — see SCOPE) ─────────
field_mat    <- matrix(0, nrow = N_TRIALS, ncol = NC, dimnames = list(NULL, candidates))
# Per-trial seed line for each candidate (0 for a trial where it missed
# the field — seed is undefined there, and 0 is a safe placeholder since
# every sum below that uses seed_mat is always weighted by field_mat, so
# a missed trial's 0 never contributes to a "seed among in-field trials"
# average; see the rooting-interest section further down).
seed_mat     <- matrix(0, nrow = N_TRIALS, ncol = NC, dimnames = list(NULL, candidates))
auto_count   <- setNames(integer(NC), candidates)
atlarge_count<- setNames(integer(NC), candidates)
seed_sum     <- setNames(numeric(NC), candidates)
seed_bucket  <- matrix(0L, nrow = NC, ncol = 16, dimnames = list(candidates, NULL))
bucket_trials<- matrix(0L, nrow = NC, ncol = MAX_REM + 1, dimnames = list(candidates, NULL))
bucket_field <- matrix(0L, nrow = NC, ncol = MAX_REM + 1, dimnames = list(candidates, NULL))

# Pre-draw every remaining regular-season game's outcome for every trial
# up front (one big vectorized draw), same as update_cfb_playoff.R's
# `outcomes` matrix — this is also exactly what the rooting-interest
# matrix-multiply trick below needs: games x trials, aligned to `remaining`.
n_rem_games <- nrow(remaining)
if (n_rem_games > 0) {
  outcomes <- matrix(runif(n_rem_games * N_TRIALS), nrow = n_rem_games) < remaining$p_home
} else {
  outcomes <- matrix(logical(0), nrow = 0, ncol = N_TRIALS)
}

message("  Running ", N_TRIALS, " Monte Carlo trials over ", n_rem_games,
        " remaining games and ", length(conf_names_auto_bid), " conference tournaments...")
t0 <- Sys.time()
for (t in seq_len(N_TRIALS)) {
  # Regular season: resolve this trial's remaining-game winners and layer
  # their Resume Score contribution onto net0 — identical formula to
  # update_cbb.R's own resume_score computation, just applied to simulated
  # instead of already-played games.
  reg_add <- setNames(numeric(NT), all_teams)
  if (n_rem_games > 0) {
    home_wins  <- outcomes[, t]
    winner_vec <- ifelse(home_wins, remaining$home, remaining$away)
    loser_vec  <- ifelse(home_wins, remaining$away, remaining$home)
    cw <- pmax(0, elo0[loser_vec]  - WIN_BASE)
    ra <- tapply(cw, winner_vec, sum); reg_add[names(ra)] <- reg_add[names(ra)] + as.numeric(ra)
    cl <- pmax(0, (LOSS_BASE - elo0[winner_vec]) / LOSS_DIVISOR)
    rl <- tapply(cl, loser_vec, sum);  reg_add[names(rl)] <- reg_add[names(rl)] - as.numeric(rl)
  } else {
    winner_vec <- character(0)
  }
  pretourney_net <- net0 + reg_add

  # Conference tournaments: each eligible conference seeds its own bracket
  # by this trial's simulated end-of-regular-season net (see CONFERENCE
  # TOURNAMENT MODEL at top of file), then plays it out round by round.
  tourney_add <- setNames(numeric(NT), all_teams)
  auto_team   <- setNames(rep(NA_character_, length(conf_names_auto_bid)), conf_names_auto_bid)
  for (conf in conf_names_auto_bid) {
    members <- conf_teams[[conf]]
    ordered <- members[order(-pretourney_net[members])]
    res <- simulate_conf_tourney(ordered)
    auto_team[[conf]] <- res$champion
    if (length(res$winners)) {
      cw <- pmax(0, elo0[res$losers]  - WIN_BASE)
      aw <- tapply(cw, res$winners, sum); tourney_add[names(aw)] <- tourney_add[names(aw)] + as.numeric(aw)
      cl <- pmax(0, (LOSS_BASE - elo0[res$winners]) / LOSS_DIVISOR)
      al <- tapply(cl, res$losers, sum);  tourney_add[names(al)] <- tourney_add[names(al)] - as.numeric(al)
    }
  }

  final_net <- pretourney_net + tourney_add
  final_rs  <- sign(final_net) * abs(final_net)^0.25

  auto_teams_this <- unname(auto_team[!is.na(auto_team)])
  non_auto_pool   <- setdiff(eligible_teams, auto_teams_this)
  at_large_n      <- max(0L, TOTAL - length(auto_teams_this))
  at_large <- non_auto_pool[order(-final_rs[non_auto_pool])]
  at_large <- head(at_large, at_large_n)
  field <- c(auto_teams_this, at_large)

  seeds <- assign_seeds(auto_teams_this, at_large, final_rs)
  auto_set <- auto_teams_this  # for membership checks below

  for (tm in candidates) {
    in_field <- tm %in% field
    if (in_field) {
      field_mat[t, tm] <- 1
      sd <- seeds[[tm]]
      seed_mat[t, tm] <- sd
      seed_sum[[tm]] <- seed_sum[[tm]] + sd
      seed_bucket[tm, sd] <- seed_bucket[tm, sd] + 1L
      if (tm %in% auto_set) auto_count[[tm]] <- auto_count[[tm]] + 1L
      else atlarge_count[[tm]] <- atlarge_count[[tm]] + 1L
    }
    w <- sum(winner_vec == tm)
    bucket_trials[tm, w + 1L] <- bucket_trials[tm, w + 1L] + 1L
    if (in_field) bucket_field[tm, w + 1L] <- bucket_field[tm, w + 1L] + 1L
  }

  if (t %% 500 == 0) message("    ...", t, "/", N_TRIALS, " trials (",
                              round(as.numeric(Sys.time() - t0, units = "secs")), "s elapsed)")
}
message("  Simulation done in ", round(as.numeric(Sys.time() - t0, units = "secs")), "s.")

# ================================================================
# Per-team "what would help" rooting-interest computation — ranked by
# AVERAGE SEED SPOTS GAINED, not by field-chance swing: e.g. a game whose
# outcome is worth 1.0 here means that, averaged across the simulated
# seasons where this team makes the field at all, winning it is worth
# about one full seed line (a 2 seed instead of a 3, on average) rather
# than some fractional improvement. This is deliberately conditioned on
# ALREADY being in the field — a team that sometimes misses the field
# entirely has no seed in those trials to average in, so (same spirit as
# field_mat elsewhere) this only ever averages over trials where the team
# made the field, for either side of the conditioning game. A team whose
# own field chances actually swing on a given game is better read from
# its own field_pct/scenario numbers elsewhere in this JSON, not from
# this seed-based list.
#
# Mechanics: `outcomes` (games x trials) records which side won each
# remaining game; `field_mat`/`seed_mat` (trials x candidates) record
# whether, and at what seed, each candidate made the field that trial —
# `seed_mat` is 0 for a missed-field trial, so summing it is always safe
# as long as it's divided by the matching field_mat-based in-field count,
# not by the raw trial count. Same matrix-multiply trick as
# update_cfb_playoff.R's team_rooting_games(), extended with a second
# pair of multiplications for the seed sums themselves.
# ================================================================
if (n_rem_games > 0) {
  O <- outcomes * 1
  cnt_home_infield <- O %*% field_mat          # games x candidates
  cnt_away_infield <- (1 - O) %*% field_mat
  sum_seed_home    <- O %*% seed_mat
  sum_seed_away    <- (1 - O) %*% seed_mat
  avg_seed_if_home_wins <- sum_seed_home / pmax(1, cnt_home_infield)
  avg_seed_if_away_wins <- sum_seed_away / pmax(1, cnt_away_infield)
} else {
  avg_seed_if_home_wins <- matrix(numeric(0), nrow = 0, ncol = NC, dimnames = list(NULL, candidates))
  avg_seed_if_away_wins <- matrix(numeric(0), nrow = 0, ncol = NC, dimnames = list(NULL, candidates))
  cnt_home_infield <- matrix(numeric(0), nrow = 0, ncol = NC, dimnames = list(NULL, candidates))
  cnt_away_infield <- matrix(numeric(0), nrow = 0, ncol = NC, dimnames = list(NULL, candidates))
}

# ── "Teams to root against" — a TEAM-level complement to the per-game
# rooting cards above, not a replacement for them. The per-game cards
# only cover a team's own remaining REGULAR-SEASON schedule — they can't
# say anything about another bubble team's upcoming conference
# tournament run, since who that team will even play in its own
# tournament isn't known yet (and is itself being simulated, trial by
# trial, inside this same script). "Root against Team X" sidesteps that
# entirely: instead of conditioning on one specific game's outcome, this
# conditions on whether candidate X makes the field AT ALL that trial —
# which already reflects X's ENTIRE remaining run, regular season and
# conference tournament combined, however many games that turns out to
# be, win or lose. The question answered is "across every simulated
# season, when Team X is the one that makes the NCAA Tournament field
# (vs. when it isn't), how does MY OWN average seed change?" — same
# seed-spots-gained framing as the per-game cards, just conditioned on
# an opponent's field status instead of one game's winner.
#
# Same matrix-multiply trick as the per-game version above, just run
# against field_mat/seed_mat directly instead of against `outcomes`:
# t(field_mat) %*% field_mat gives, for every (X, team) pair, the trial
# count where BOTH made the field — exactly the "X in" denominator team_
# rooting_games() gets from `O %*% field_mat` for a single game. The
# complementary "X missed the field" sums/counts fall out for free by
# subtracting from each team's own column total (fc_vec/seed_sum), since
# summing over ALL trials and summing over "X made the field" trials
# differ by exactly "X missed the field" trials — no second matrix
# multiply needed.
field_mat_num <- field_mat * 1
cnt_both_in       <- t(field_mat_num) %*% field_mat_num   # [X, team]: trials where X and team both made the field
sum_seed_if_X_in  <- t(field_mat_num) %*% seed_mat        # [X, team]: team's seed-sum over trials where X made the field
fc_vec        <- colSums(field_mat_num)                   # trials each team made the field (== `fc` in teams_json below)
total_seed_vec<- colSums(seed_mat)                        # each team's seed-sum over ALL trials (== seed_sum)

cnt_X_out_team_in <- matrix(fc_vec, nrow = NC, ncol = NC, byrow = TRUE,
                             dimnames = list(candidates, candidates)) - cnt_both_in
sum_seed_if_X_out <- matrix(total_seed_vec, nrow = NC, ncol = NC, byrow = TRUE,
                             dimnames = list(candidates, candidates)) - sum_seed_if_X_in

avg_seed_if_X_in  <- sum_seed_if_X_in  / pmax(1, cnt_both_in)
avg_seed_if_X_out <- sum_seed_if_X_out / pmax(1, cnt_X_out_team_in)

# Same thin-sample guard as MIN_SEED_TRIALS below, applied here too (used
# before that constant is defined, so repeated rather than shared — both
# equal the same 1%-of-trials floor).
MIN_ROOT_AGAINST_TRIALS <- max(20, round(N_TRIALS * 0.01))

# A near-lock-vs-near-lock game (either side winning >97%+ of the time)
# has a thin, noisy "if the favorite actually lost" branch — averaging
# seed over a handful of fluke in-field trials produces a huge-looking
# but spurious "spots gained" number, not a real conditional effect.
# Requiring a real in-field sample on BOTH sides of the conditioning game
# floors this out while leaving genuinely close games untouched. Applied
# to the in-field counts specifically (not the raw home/away trial
# counts), since that in-field subset is always the smaller, binding
# constraint — it's what the seed average actually divides by.
MIN_SEED_TRIALS <- max(20, round(N_TRIALS * 0.01))

team_rooting_games <- function(team) {
  if (n_rem_games == 0) return(list())
  # unname() right away: `!is.na(conf_of_team[remaining$home])` looks up a
  # NAMED vector (conf_of_team) by `remaining$home`, so R attaches those
  # team names onto that whole logical expression — which which() then
  # carries onto `eligible`'s own names, and (crucially) names can repeat
  # here, since the same team is `remaining$home` in many different games.
  # Left alone, those names ride all the way through to the lapply() below
  # and jsonlite's toJSON() sees a NAMED list and writes it as a JSON
  # OBJECT instead of an array — which is exactly what shipped at first
  # here (confirmed against the live CBB_BracketSim_<yr>.json: team names
  # as object keys, duplicates even getting R's ".1"-style disambiguation
  # suffix) and silently broke the frontend's rooting_games.map() call.
  # R/update_cfb_playoff.R's own team_rooting_games() never hits this: it
  # builds its candidate list with a plain for-loop + explicit `[[length+1]]`
  # append, which drops names as a side effect — ported here as a direct
  # lapply() over the (named) vector instead, which doesn't.
  eligible <- unname(which(remaining$home != team & remaining$away != team &
                     !is.na(conf_of_team[remaining$home]) & !is.na(conf_of_team[remaining$away]) &
                     cnt_home_infield[, team] >= MIN_SEED_TRIALS & cnt_away_infield[, team] >= MIN_SEED_TRIALS))
  if (!length(eligible)) return(list())
  spots <- abs(avg_seed_if_home_wins[eligible, team] - avg_seed_if_away_wins[eligible, team])
  keep <- unname(eligible[order(spots, decreasing = TRUE)][seq_len(min(5L, length(eligible)))])
  unname(lapply(keep, function(i) {
    sa <- unname(avg_seed_if_home_wins[i, team]); sb <- unname(avg_seed_if_away_wins[i, team])
    home_helps <- sa <= sb  # lower seed number is better
    list(team_to_win = if (home_helps) remaining$home[i] else remaining$away[i],
         team_to_lose = if (home_helps) remaining$away[i] else remaining$home[i],
         date = remaining$date[i],
         seed_if_happens = round(if (home_helps) sa else sb, 2),
         seed_if_not      = round(if (home_helps) sb else sa, 2),
         spots_gained     = round(abs(sa - sb), 2))
  }))
}

# "Teams to root against" — see the big comment above avg_seed_if_X_in/
# avg_seed_if_X_out for the full mechanics. Only ever surfaces a team X
# whose making the field is correlated with a WORSE average seed for
# `team` (never the reverse — if X missing the field would hurt `team`,
# that's "root FOR X", a different list this doesn't build, since the
# ask here was specifically for who to root against). Same top-5-by-
# magnitude cutoff and thin-sample floor as team_rooting_games() above.
team_root_against <- function(team) {
  others <- setdiff(candidates, team)
  if (!length(others)) return(list())
  cnt_in  <- cnt_both_in[others, team]
  cnt_out <- cnt_X_out_team_in[others, team]
  eligible <- others[cnt_in >= MIN_ROOT_AGAINST_TRIALS & cnt_out >= MIN_ROOT_AGAINST_TRIALS]
  if (!length(eligible)) return(list())
  seed_if_in  <- avg_seed_if_X_in[eligible, team]
  seed_if_out <- avg_seed_if_X_out[eligible, team]
  # Positive spots_gained means `team`'s average seed is WORSE (higher
  # seed number) in trials where X made the field than in trials where
  # it didn't — i.e. rooting against X (wanting it OUT of the field)
  # helps `team`. Negative means the opposite (X missing would hurt
  # `team`) — excluded here on purpose, see comment above.
  spots_gained <- seed_if_in - seed_if_out
  helps_vec <- setNames(spots_gained, eligible)
  helps_vec <- helps_vec[helps_vec > 0]
  if (!length(helps_vec)) return(list())
  keep <- names(sort(helps_vec, decreasing = TRUE))[seq_len(min(5L, length(helps_vec)))]
  unname(lapply(keep, function(x) {
    list(team = x,
         seed_if_misses_field = round(unname(avg_seed_if_X_out[x, team]), 2),
         seed_if_makes_field  = round(unname(avg_seed_if_X_in[x, team]), 2),
         spots_gained         = round(unname(helps_vec[x]), 2))
  }))
}

team_remaining_games <- function(team) {
  n <- team_n_remaining[[team]]
  if (n == 0) return(list())
  rows <- remaining[remaining$home == team | remaining$away == team, ]
  lapply(seq_len(nrow(rows)), function(i) {
    r <- rows[i, ]
    is_home <- identical(r$home, team)
    opp <- if (is_home) r$away else r$home
    wp <- win_prob_home(r$home, r$away, r$neutral)
    list(opponent = opp, home = is_home, neutral = isTRUE(r$neutral),
         win_prob = round(if (is_home) wp else (1 - wp), 4),
         conference_game = isTRUE(!is.na(conf_of_team[[team]]) && !is.na(conf_of_team[[opp]]) &&
                                   conf_of_team[[team]] == conf_of_team[[opp]]))
  })
}

team_win_buckets <- function(team) {
  n <- team_n_remaining[[team]]
  lapply(0:n, function(w) {
    tr <- bucket_trials[team, w + 1L]; fl <- bucket_field[team, w + 1L]
    list(wins = w, trials = as.integer(tr), field_pct = if (tr > 0) round(fl / tr, 4) else NA)
  })
}

teams_json <- lapply(candidates, function(tm) {
  fc <- sum(field_mat[, tm])
  list(
    team = tm,
    conference = unname(conf0[[tm]]),
    elo = round(elo0[[tm]], 1),
    resume_score = round(resume0[[tm]], 4),
    record = if (!is.na(wins0[[tm]])) paste0(wins0[[tm]], "-", losses0[[tm]]) else NA,
    auto_bid_pct  = round(auto_count[[tm]]    / N_TRIALS, 4),
    at_large_pct  = round(atlarge_count[[tm]] / N_TRIALS, 4),
    field_pct     = round(fc / N_TRIALS, 4),
    missed_pct    = round(1 - fc / N_TRIALS, 4),
    avg_seed_if_in = if (fc > 0) round(seed_sum[[tm]] / fc, 2) else NA,
    seed_probs = lapply(1:16, function(s) list(seed = s, pct = round(seed_bucket[tm, s] / N_TRIALS, 4))),
    remaining_games = team_remaining_games(tm),
    rooting_games = team_rooting_games(tm),
    root_against = team_root_against(tm),
    scenario = list(
      games_remaining = team_n_remaining[[tm]],
      win_out_pct = {
        n <- team_n_remaining[[tm]]
        b <- bucket_trials[tm, n + 1L]; f <- bucket_field[tm, n + 1L]
        if (b > 0) round(f / b, 4) else NA
      },
      buckets = team_win_buckets(tm)
    )
  )
})

out_json <- list(
  season = CURRENT_SEASON,
  updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
  n_trials = N_TRIALS,
  hca = HCA,
  total_bids = TOTAL,
  num_auto_bid_conferences = length(conf_names_auto_bid),
  bracket_relevant_count = NC,
  methodology = paste0(
    "Server-side Monte Carlo simulation (", N_TRIALS, " trials/update), published for the top ", NC,
    " teams by current Resume Score (every realistic auto-bid, at-large, bubble, and ‘missed the bracket’ ",
    "team). Each remaining regular-season game's winner is drawn from the same Elo win-probability formula used ",
    "elsewhere on this site (", HCA, " HCA); Elo itself is never updated mid-simulation. Each conference's auto ",
    "bid is decided by simulating that conference's own single-elimination tournament (standard seeded bracket, ",
    "neutral-site Elo win probabilities each round), seeded by that trial's simulated end-of-regular-season ",
    "Resume Score — an approximation, since this pipeline doesn't retain a conference-only game log to seed ",
    "by true conference standings instead. At-large selection and seeding both use Resume Score, with the same ",
    "First Four slotting logic as the deterministic bracket shown elsewhere on this tab. Rooting-interest games ",
    "are ranked by average seed spots gained — e.g. a value of 1.0 means that result is worth about one full ",
    "seed line (a 2 seed instead of a 3, on average), computed only across simulated seasons where the team ",
    "makes the field either way. 'Teams to root against' extends the same idea from one specific game to ",
    "another team's entire remaining season (regular season and conference tournament combined): it compares, ",
    "across every simulated season, this team's average seed when that other team DOES make the field against ",
    "its average seed when that other team DOESN'T — so it covers a bubble rival's conference tournament run ",
    "even though no specific future matchup for it can be pinned down yet."
  ),
  teams = teams_json
)

out_path <- file.path(OUT_DIR, paste0("CBB_BracketSim_", CURRENT_SEASON, ".json"))
write(toJSON(out_json, auto_unbox = TRUE, null = "null", na = "null", pretty = FALSE), out_path)
message("  -> wrote ", out_path, " (", round(file.info(out_path)$size / 1024), " KB)")
message("CBB Bracket Sim done.")
