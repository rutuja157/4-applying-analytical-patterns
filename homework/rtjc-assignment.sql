--Row counts (helps spot empty tables)
-- SELECT 'players' AS tbl, COUNT(*) AS rows FROM public.players
-- UNION ALL
-- SELECT 'player_seasons', COUNT(*) FROM public.player_seasons
-- UNION ALL
-- SELECT 'player_scd', COUNT(*) FROM public.player_scd;

-- Peek a few seasons to see the format
-- SELECT season
-- FROM public.player_seasons
-- GROUP BY season
-- ORDER BY season
-- LIMIT 10;

----- Any duplicate names in players?
-- SELECT TRIM(player_name) AS player_name,
--        COUNT(*)          AS row_count,
--        ARRAY_AGG(DISTINCT scoring_class) AS scoring_classes
-- FROM public.players
-- GROUP BY TRIM(player_name)
-- HAVING COUNT(*) > 1
-- ORDER BY row_count DESC, player_name
-- LIMIT 25;
-------

-- ===========================================================
-- Step 2 — Normalize names, de‑dupe joins, and (re)build player_scd
-- ===========================================================

/* 1) Normalize and de‑dupe players
      - TRIM() names to remove stray spaces
      - Keep exactly ONE row per player_name deterministically
      - If you have a stable id/timestamp, prefer that in ORDER BY;
        here we use scoring_class then name for determinism. */
WITH players_unique AS (
  SELECT player_name, scoring_class
  FROM (
    SELECT
      TRIM(player_name) AS player_name,
      scoring_class,
      ROW_NUMBER() OVER (
        PARTITION BY TRIM(player_name)
        ORDER BY scoring_class, TRIM(player_name)
      ) AS rn
    FROM public.players
  ) x
  WHERE rn = 1
),

/* 2) Normalize and de‑dupe player_seasons (one row per player, season) */
seasons_raw AS (
  SELECT DISTINCT
    TRIM(ps.player_name) AS player_name,
    ps.season::int       AS season_year
  FROM public.player_seasons ps
),

/* 3) Only keep players that exist in the de‑duped players list */
seasons_scoped AS (
  SELECT sr.*
  FROM seasons_raw sr
  JOIN players_unique pu
    ON pu.player_name = sr.player_name
),

/* 4) Global season bounds */
bounds AS (
  SELECT MIN(season_year) AS min_year, MAX(season_year) AS max_year
  FROM seasons_scoped
),

/* 5) Calendar of seasons in range */
calendar AS (
  SELECT generate_series(min_year, max_year) AS season_year
  FROM bounds
),

/* 6) Dense player × season grid for all de‑duped players */
players_x_calendar AS (
  SELECT pu.player_name, c.season_year
  FROM players_unique pu
  CROSS JOIN calendar c
),

/* 7) Mark whether the player played in that season */
player_season_flags AS (
  SELECT
    pxc.player_name,
    pxc.season_year,
    (ss.player_name IS NOT NULL) AS played
  FROM players_x_calendar pxc
  LEFT JOIN seasons_scoped ss
    ON ss.player_name = pxc.player_name
   AND ss.season_year = pxc.season_year
),

/* 8) Previous season's played flag */
with_prev AS (
  SELECT
    psf.*,
    LAG(psf.played) OVER (
      PARTITION BY psf.player_name
      ORDER BY psf.season_year
    ) AS prev_played
  FROM player_season_flags psf
),

/* 9) Flag seasons where the player just retired */
with_retire_flag AS (
  SELECT
    wp.*,
    (wp.prev_played = TRUE AND wp.played = FALSE) AS retired_flag
  FROM with_prev wp
),

/* 10) Cumulative count of prior retire events (up to previous season) */
with_retire_csum AS (
  SELECT
    wrf.*,
    SUM(CASE WHEN wrf.retired_flag THEN 1 ELSE 0 END) OVER (
      PARTITION BY wrf.player_name
      ORDER BY wrf.season_year
      ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
    ) AS retired_event_count_before
  FROM with_retire_flag wrf
),

/* 11) Human‑readable state per season */
state_by_season AS (
  SELECT
    wrc.player_name,
    wrc.season_year,
    wrc.played,
    CASE
      WHEN wrc.played = TRUE  AND wrc.prev_played IS NULL THEN 'New'
      WHEN wrc.played = TRUE  AND wrc.prev_played = TRUE THEN 'Continued Playing'
      WHEN wrc.played = FALSE AND wrc.prev_played = TRUE THEN 'Retired'
      WHEN wrc.played = TRUE  AND wrc.prev_played = FALSE THEN 'Returned from Retirement'
      WHEN wrc.played = FALSE AND wrc.prev_played = FALSE AND wrc.retired_event_count_before > 0 THEN 'Stayed Retired'
      ELSE NULL
    END AS player_state
  FROM with_retire_csum wrc
),

/* 12) Debut season per player (so we drop pre‑debut seasons) */
first_year AS (
  SELECT player_name, MIN(season_year) AS first_season
  FROM seasons_scoped
  GROUP BY player_name
),

/* 13) Keep seasons on/after debut */
filtered AS (
  SELECT s.player_name, s.season_year, s.played, s.player_state
  FROM state_by_season s
  JOIN first_year f
    ON f.player_name = s.player_name
   AND s.season_year >= f.first_season
),

/* 14) Group contiguous ACTIVE streaks */
active_runs AS (
  SELECT
    f.*,
    CASE WHEN f.played
         THEN f.season_year
              - ROW_NUMBER() OVER (PARTITION BY f.player_name, f.played ORDER BY f.season_year)
         ELSE NULL
    END AS grp_active
  FROM filtered f
),

/* 15) Compute start/end of the current active streak (NULL for inactive) */
with_bounds AS (
  SELECT
    ar.player_name,
    ar.season_year,
    ar.played,
    ar.player_state,
    CASE WHEN ar.played
         THEN MIN(ar.season_year) OVER (PARTITION BY ar.player_name, ar.grp_active)
    END AS start_season_year,
    CASE WHEN ar.played
         THEN MAX(ar.season_year) OVER (PARTITION BY ar.player_name, ar.grp_active)
    END AS end_season_year
  FROM active_runs ar
),

/* 16) Deterministic de‑duplication per (player, season)
       - Prefer ACTIVE rows, then rows with non‑NULL bounds */
deduped AS (
  SELECT
    wb.*,
    ROW_NUMBER() OVER (
      PARTITION BY wb.player_name, wb.season_year
      ORDER BY
        wb.played DESC,
        (wb.start_season_year IS NOT NULL) DESC,
        wb.start_season_year DESC NULLS LAST,
        wb.end_season_year   DESC NULLS LAST,
        wb.player_state
    ) AS rn
  FROM with_bounds wb
  WHERE wb.player_state IS NOT NULL
)

-- 17) Final write (TRUNCATE keeps PK intact; insert only rn=1 rows)
-- TRUNCATE TABLE public.player_scd;

INSERT INTO public.player_scd
  (player_name, scoring_class, is_active, current_season, start_season, end_season)
SELECT
  d.player_name,
  pu.scoring_class,                 -- from de‑duplicated players
  d.played AS is_active,
  d.season_year AS current_season,
  CASE WHEN d.played THEN d.start_season_year END AS start_season,
  CASE WHEN d.played THEN d.end_season_year   END AS end_season
FROM deduped d
JOIN players_unique pu
  ON pu.player_name = d.player_name
WHERE d.rn = 1
ORDER BY d.player_name, d.season_year;
----------

SELECT COUNT(*) AS scd_rows FROM public.player_scd;

----------
--— GROUPING SETS (player×team, team)
WITH base AS (
  SELECT
    gd.player_name,
    gd.team_abbreviation AS team,
    COALESCE(gd.pts::int, (2*gd.fgm + gd.fg3m + gd.ftm)::int) AS points
  FROM public.game_details gd
)
SELECT
  player_name,
  team,
  COUNT(*)    AS games_played,
  SUM(points) AS points_total,
  GROUPING(player_name) AS g_player,
  GROUPING(team)        AS g_team
FROM base
GROUP BY GROUPING SETS (
  (player_name, team),  -- per player × team
  (team)                -- per team overall
)
ORDER BY g_player, g_team,
         player_name NULLS FIRST, team NULLS FIRST
LIMIT 200;

--— Most points scored by a player for one team
WITH base AS (
  SELECT
    gd.player_name,
    gd.team_abbreviation AS team,
    COALESCE(CAST(gd.pts AS int),
             CAST( (COALESCE(gd.fgm,0)*2
                   + COALESCE(gd.fg3m,0)
                   + COALESCE(gd.ftm,0)) AS int)
    ) AS points
  FROM public.game_details gd
),
agg AS (
  SELECT player_name, team, SUM(points) AS points_total
  FROM base
  GROUP BY player_name, team
)
SELECT player_name, team, points_total
FROM agg
ORDER BY points_total DESC, player_name, team
LIMIT 10;

---
-- Which team won the most games?
-- (We compute team points per game, compare to the opponent in the same game, then count wins.)
WITH base AS (
  SELECT
    gd.game_id,
    gd.team_abbreviation AS team,
    COALESCE(gd.pts::int, (2*gd.fgm + gd.fg3m + gd.ftm)::int) AS points
  FROM public.game_details gd
),
team_game_pts AS (                   -- points per (game, team)
  SELECT game_id, team, SUM(points) AS team_points
  FROM base
  GROUP BY game_id, team
),
paired AS (                          -- pair each team with its opponent
  SELECT
    a.game_id,
    a.team        AS team,
    a.team_points AS team_points,
    b.team        AS opp_team,
    b.team_points AS opp_points
  FROM team_game_pts a
  JOIN team_game_pts b
    ON a.game_id = b.game_id
   AND a.team <> b.team
),
wins AS (
  SELECT team, COUNT(*) AS wins_total
  FROM paired
  WHERE team_points > opp_points
  GROUP BY team
)
SELECT team, wins_total
FROM wins
ORDER BY wins_total DESC, team
LIMIT 20;


---------
-- — Most wins a team has in any 90‑game stretch
-- (Uses game_id to order games; points are null‑safe.)

WITH base AS (
  SELECT
    gd.game_id,
    gd.team_abbreviation AS team,
    COALESCE(CAST(gd.pts AS int),
             CAST( (COALESCE(gd.fgm,0)*2
                   + COALESCE(gd.fg3m,0)
                   + COALESCE(gd.ftm,0)) AS int)
    ) AS points
  FROM public.game_details gd
),
team_game_pts AS (          -- total points for (game, team)
  SELECT game_id, team, SUM(points) AS team_points
  FROM base
  GROUP BY game_id, team
),
paired AS (                 -- compare to opponent in the same game
  SELECT
    a.game_id,
    a.team,
    a.team_points,
    b.team        AS opp_team,
    b.team_points AS opp_points
  FROM team_game_pts a
  JOIN team_game_pts b
    ON a.game_id = b.game_id
   AND a.team <> b.team
),
flags AS (
  SELECT
    team,
    game_id,
    (team_points > opp_points) AS is_win
  FROM paired
),
rolled AS (
  SELECT
    team,
    game_id,
    SUM(CASE WHEN is_win THEN 1 ELSE 0 END)
      OVER (PARTITION BY team ORDER BY game_id
            ROWS BETWEEN 89 PRECEDING AND CURRENT ROW) AS wins_last_30
  FROM flags
)
SELECT team, MAX(wins_last_30) AS max_wins_in_any_30_game_span
FROM rolled
GROUP BY team
ORDER BY max_wins_in_any_30_game_span DESC, team;


-- Longest streak where LeBron James scored more than 10 points in consecutive games.

WITH base AS (
  SELECT
    gd.game_id,
    COALESCE(CAST(gd.pts AS int),
             CAST((COALESCE(gd.fgm,0)*2 + COALESCE(gd.fg3m,0) + COALESCE(gd.ftm,0)) AS int)
    ) AS points
  FROM public.game_details gd
  WHERE TRIM(gd.player_name) = 'LeBron James'
),
flags AS (
  SELECT game_id, (points > 10) AS over10 FROM base
),
streak_groups AS (  -- group consecutive TRUEs by accumulating FALSEs
  SELECT
    game_id,
    over10,
    SUM(CASE WHEN over10 THEN 0 ELSE 1 END)
      OVER (ORDER BY game_id ROWS UNBOUNDED PRECEDING) AS grp
  FROM flags
),
streak_lengths AS (
  SELECT grp, COUNT(*) AS streak_len
  FROM streak_groups
  WHERE over10 = TRUE
  GROUP BY grp
)
SELECT COALESCE(MAX(streak_len), 0) AS longest_over10_streak
FROM streak_lengths;
-------------------------