# ================================================================
# R/update_nhl.R  —  NHL Elo, 2013–current
# Data: ESPN scoreboard API (dates=YYYYMMDD)
#
# FIXES:
#  1. Filter out All-Star / Heritage Classic / outdoor game "teams"
#     by checking against allowlist of real NHL franchises
#  2. Comprehensive historical alias map (Thrashers→Jets, Coyotes→
#     Utah HC, Nordiques, Whalers, etc.)
#  3. Scores <2 filtered as likely All-Star skill competition results
# ================================================================
suppressPackageStartupMessages({
  library(dplyr); library(readr); library(httr); library(jsonlite)
})
source("R/elo_engine.R")

CURRENT_YEAR  <- as.integer(format(Sys.Date(), "%Y"))
CURRENT_MONTH <- as.integer(format(Sys.Date(), "%m"))
# NHL season: Oct(yr) through Jun(yr+1); CSV named by spring year
# e.g. 2024-25 season → season 2025
CURRENT_SEASON <- if (CURRENT_MONTH >= 10) CURRENT_YEAR + 1L else CURRENT_YEAR
NEXT_SEASON    <- CURRENT_SEASON + 1L
# Update all seasons from 2014 (first full season) through current
# This fixes any historical inaccuracies and keeps current season fresh
SEASONS <- 2014:CURRENT_SEASON
message("NHL: updating seasons 2014-", CURRENT_SEASON)

# ── Recent-seasons-only mode ─────────────────────────────────────
# NHL re-fetches EVERY calendar day of EVERY season back to 2014 (see
# fetch_nhl_season()/fetch_day() below) on every single run — ~260 days
# x 13 seasons = ~3,200+ ESPN API calls, even though 12 of those seasons
# are long over and their CSVs never change. Same wasteful pattern CBB
# had (see CBB_RECENT_ONLY in R/update_cbb.R), same fix: a standalone,
# more-frequent workflow sets NHL_RECENT_ONLY=1 to restrict this run to
# just the previous + current season (the only two that can actually
# change), while the existing twice-daily full-history job keeps
# covering 2014-current as the source of truth for everything else.
if (identical(Sys.getenv("NHL_RECENT_ONLY"), "1")) {
  SEASONS <- (CURRENT_SEASON - 1L):CURRENT_SEASON
  message("NHL_RECENT_ONLY=1 — restricting this run to seasons ",
          paste(SEASONS, collapse = ", "), " only.")
}

OUT_DIR  <- "docs/NHL/data"
dir.create(OUT_DIR, showWarnings = FALSE, recursive = TRUE)

# ── Allowlist of real NHL franchises (all eras) ───────────────
# "Utah Mammoth" added below: the Arizona Coyotes relocated to Utah for
# 2024-25 under the placeholder name "Utah Hockey Club", then took the
# permanent name "Utah Mammoth" starting the 2025-26 season — ESPN's API
# reports the new displayName, and without it here every game "Utah
# Mammoth" plays in gets silently filtered out by the `%in% NHL_SET` check
# in parse_event(), which is why the team vanished from the output
# entirely (31 teams instead of 32) rather than just showing 0 games.
NHL_TEAMS <- c(
  "Anaheim Ducks","Atlanta Thrashers","Arizona Coyotes","Utah Hockey Club",
  "Utah HC","Utah Mammoth","Boston Bruins","Buffalo Sabres","Calgary Flames",
  "Carolina Hurricanes","Hartford Whalers","Chicago Blackhawks",
  "Colorado Avalanche","Quebec Nordiques","Columbus Blue Jackets",
  "Dallas Stars","Minnesota North Stars","Detroit Red Wings",
  "Edmonton Oilers","Florida Panthers","Los Angeles Kings",
  "Minnesota Wild","Montréal Canadiens","Montreal Canadiens",
  "Nashville Predators","New Jersey Devils","New York Islanders",
  "New York Rangers","Ottawa Senators","Philadelphia Flyers",
  "Pittsburgh Penguins","San Jose Sharks","Seattle Kraken",
  "St. Louis Blues","Tampa Bay Lightning","Toronto Maple Leafs",
  "Vancouver Canucks","Vegas Golden Knights","Washington Capitals",
  "Winnipeg Jets"
)
NHL_SET <- toupper(NHL_TEAMS)

# ── Division map (covers all realignment eras) ────────────────
DIVS <- c(
  # Atlantic
  "Boston Bruins"="Atlantic","Buffalo Sabres"="Atlantic",
  "Detroit Red Wings"="Atlantic","Florida Panthers"="Atlantic",
  "Montréal Canadiens"="Atlantic","Montreal Canadiens"="Atlantic",
  "Ottawa Senators"="Atlantic","Tampa Bay Lightning"="Atlantic",
  "Toronto Maple Leafs"="Atlantic",
  # Metropolitan
  "Carolina Hurricanes"="Metropolitan","Columbus Blue Jackets"="Metropolitan",
  "New Jersey Devils"="Metropolitan","New York Islanders"="Metropolitan",
  "New York Rangers"="Metropolitan","Philadelphia Flyers"="Metropolitan",
  "Pittsburgh Penguins"="Metropolitan","Washington Capitals"="Metropolitan",
  # Central
  "Arizona Coyotes"="Central","Utah Hockey Club"="Central","Utah HC"="Central",
  "Utah Mammoth"="Central",
  "Chicago Blackhawks"="Central","Colorado Avalanche"="Central",
  "Dallas Stars"="Central","Minnesota Wild"="Central",
  "Nashville Predators"="Central","St. Louis Blues"="Central",
  "Winnipeg Jets"="Central","Atlanta Thrashers"="Central",
  # Pacific
  "Anaheim Ducks"="Pacific","Calgary Flames"="Pacific",
  "Edmonton Oilers"="Pacific","Los Angeles Kings"="Pacific",
  "San Jose Sharks"="Pacific","Seattle Kraken"="Pacific",
  "Vancouver Canucks"="Pacific","Vegas Golden Knights"="Pacific",
  # Pre-2013 conferences (for older seasons if added later)
  "Hartford Whalers"="Northeast","Quebec Nordiques"="Northeast",
  "Minnesota North Stars"="Norris"
)

parse_event <- function(ev) {
  tryCatch({
    comp <- ev$competitions[[1]]
    if (!isTRUE(comp$status$type$completed)) return(NULL)
    comps <- comp$competitors
    if (length(comps) != 2) return(NULL)
    hi  <- which(sapply(comps, `[[`, "homeAway") == "home")
    ai  <- which(sapply(comps, `[[`, "homeAway") == "away")
    if (!length(hi)||!length(ai)) return(NULL)
    hs  <- suppressWarnings(as.numeric(comps[[hi]]$score))
    as_ <- suppressWarnings(as.numeric(comps[[ai]]$score))
    hn  <- comps[[hi]]$team$displayName
    an  <- comps[[ai]]$team$displayName
    # Filter: must be real teams, scores must look like hockey (2+)
    if (is.na(hs)||is.na(as_)||is.null(hn)||is.null(an)) return(NULL)
    if (!toupper(hn) %in% NHL_SET || !toupper(an) %in% NHL_SET) return(NULL)
    if (hs == as_ || (hs < 2 && as_ < 2)) return(NULL)
    # Cap margin at 4 (OT wins counted)
    wp <- pmin(max(hs,as_), min(hs,as_) + 4)
    lp <- min(hs,as_)
    # end_type: NHL points (standings_engine.R) need to know whether a game
    # ended in regulation, overtime, or a shootout — a plain win/loss count
    # can't reproduce real NHL points (2 for any win, 1 for an OT/SO loss,
    # 0 for a regulation loss) or the RW/ROW tiebreaker columns. ESPN's
    # status.type.shortDetail reads "Final" for regulation, "Final/OT" or
    # "Final/SO" otherwise (confirmed via direct API testing).
    detail <- tryCatch(comp$status$type$shortDetail %||% comp$status$type$detail %||% "", error=function(e) "")
    end_type <- if (grepl("SO", detail, fixed=TRUE)) "SO" else if (grepl("OT", detail, fixed=TRUE)) "OT" else "REG"
    gdate <- tryCatch(substr(comp$date, 1, 10), error=function(e) NA_character_)
    list(winner=if(hs>as_)hn else an, loser=if(hs>as_)an else hn,
         winner_pts=wp, loser_pts=lp,
         home=hn, away=an, date=gdate, end_type=end_type)
  }, error=function(e) NULL)
}
# %||% already defined by R/elo_engine.R, sourced above.

fetch_day <- function(ds) {
  resp <- tryCatch(
    httr::GET(
      "https://site.api.espn.com/apis/site/v2/sports/hockey/nhl/scoreboard",
      query = list(dates = ds, limit = 50),
      httr::timeout(20)
    ),
    error = function(e) NULL
  )
  if (is.null(resp) || httr::status_code(resp) != 200) return(NULL)
  data <- tryCatch(
    jsonlite::fromJSON(httr::content(resp, "text", encoding="UTF-8"),
                       simplifyVector = FALSE),
    error = function(e) NULL
  )
  if (is.null(data) || length(data$events) == 0) return(NULL)
  rows <- Filter(Negate(is.null), lapply(data$events, parse_event))
  if (!length(rows)) return(NULL)
  data.frame(
    winner     = sapply(rows, `[[`, "winner"),
    loser      = sapply(rows, `[[`, "loser"),
    winner_pts = as.numeric(sapply(rows, `[[`, "winner_pts")),
    loser_pts  = as.numeric(sapply(rows, `[[`, "loser_pts")),
    home       = sapply(rows, `[[`, "home"),
    away       = sapply(rows, `[[`, "away"),
    date       = sapply(rows, `[[`, "date"),
    end_type   = sapply(rows, `[[`, "end_type"),
    stringsAsFactors = FALSE
  )
}

fetch_nhl_season <- function(yr) {
  seas_start <- as.Date(paste0(yr - 1, "-10-01"))
  seas_end   <- min(as.Date(paste0(yr, "-06-30")), Sys.Date())
  message("  ESPN API: NHL ", yr - 1, "-", yr,
          " (", as.integer(seas_end - seas_start), " days)")
  if (seas_start > Sys.Date()) {
    message("  Season hasn\'t started yet — skipping")
    return(NULL)
  }
  dates     <- seq(seas_start, seas_end, by = "1 day")
  all_games <- list()
  n_found   <- 0L
  for (d in as.character(dates)) {
    res <- fetch_day(gsub("-", "", d))
    if (!is.null(res) && nrow(res) > 0) {
      all_games <- c(all_games, list(res))
      n_found   <- n_found + nrow(res)
    }
    Sys.sleep(0.05)
  }
  message("  Found ", n_found, " game results across ", length(dates), " dates")
  if (!length(all_games)) return(NULL)
  games <- unique(do.call(rbind, all_games))
  games[!is.na(games$winner) & games$winner != "" & games$winner != games$loser, ]
}

for (yr in SEASONS) {
  message("NHL ", yr, "...")
  g <- fetch_nhl_season(yr)
  message("  Games found: ", if(is.null(g)) "NULL" else nrow(g))
  # BUG FIX: this used to require >=50 league-wide games before writing
  # anything for a season — meaning a brand-new season (opening night
  # onward) published nothing at all for its first ~1-2 weeks, during
  # which the frontend's season picker defaults to that season's label
  # (see EloSeason.withCurrent() in utils.js) and showed "No data yet"
  # instead of real rankings. That 50-game floor was also redundant:
  # run_elo()'s own min_games (below) already halves any individual
  # team's rating on every iteration until it has played min_games games,
  # which is the actual, precise defense against small-sample Elo
  # distortion — applied per team, not as a blunt all-or-nothing gate on
  # the whole league. Now only a real zero-games case (bye week before a
  # season starts, fetch failure) skips the write.
  if (is.null(g)||nrow(g)<1) { message("  Skip — ",if(is.null(g))0 else nrow(g)," games"); next }
  message("  ", nrow(g), " games")
  elo <- run_elo(g, k=25, iters=10, min_games=4)
  elo <- attach_best_wins(elo, g)
  sos <- compute_sos(g, elo)
  out <- build_output(elo, season=yr, conf_map=DIVS, sos_map=sos)
  out_path <- file.path(OUT_DIR, paste0("NHL_Elo_", yr, ".csv"))
  out <- attach_movers(out, out_path)
  write_csv(out, out_path)
  message("  -> ", nrow(out), " teams | NA conf: ", sum(is.na(out$conference)))

  # Regular-season game log for the standings/tiebreaker engine — see the
  # matching comment in update_nba.R for why this wasn't persisted before.
  games_path <- file.path(OUT_DIR, paste0("NHL_Games_", yr, ".csv"))
  write_csv(g[, c("date","home","away","winner","loser","winner_pts","loser_pts","end_type")], games_path)
  message("  -> ", nrow(g), " games log written to ", basename(games_path))
}
