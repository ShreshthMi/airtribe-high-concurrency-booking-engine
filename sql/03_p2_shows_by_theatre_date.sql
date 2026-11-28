-- =====================================================================
-- P2: All shows on a given date at a given theatre, with show timings
-- =====================================================================
USE booking_engine;

SET @theatre_id = 1;              -- PVR Orion Mall
SET @show_date  = '2026-11-29';

-- (a) One row per show.
-- The date filter is a half-open range on start_time (not DATE(start_time) = ?)
-- so MySQL can use the index uq_show_screen_start (screen_id, start_time).
SELECT  m.title                                   AS movie,
        m.language,
        m.certificate,
        sh.format,
        sc.name                                   AS screen,
        sh.show_id,
        TIME_FORMAT(sh.start_time, '%h:%i %p')    AS show_time,
        TIME_FORMAT(sh.end_time,   '%h:%i %p')    AS end_time
FROM    shows   sh
JOIN    screen  sc ON sc.screen_id = sh.screen_id
JOIN    movie   m  ON m.movie_id   = sh.movie_id
WHERE   sc.theatre_id  = @theatre_id
  AND   sh.start_time >= @show_date
  AND   sh.start_time <  @show_date + INTERVAL 1 DAY
ORDER BY m.title, sh.start_time;

-- (b) Same data grouped the way the app shows it: one row per movie,
--     with all of its show timings for that day.
SELECT  m.title                                   AS movie,
        m.language,
        sh.format,
        GROUP_CONCAT(TIME_FORMAT(sh.start_time, '%h:%i %p')
                     ORDER BY sh.start_time SEPARATOR ', ') AS show_timings
FROM    shows   sh
JOIN    screen  sc ON sc.screen_id = sh.screen_id
JOIN    movie   m  ON m.movie_id   = sh.movie_id
WHERE   sc.theatre_id  = @theatre_id
  AND   sh.start_time >= @show_date
  AND   sh.start_time <  @show_date + INTERVAL 1 DAY
GROUP BY m.movie_id, m.title, m.language, sh.format
ORDER BY m.title;

-- (c) Bonus: the "next 7 dates" strip for the theatre, with show counts
--     (all 7 dates are listed, with 0 on days that have no shows).
WITH RECURSIVE d AS (
    SELECT CAST(@show_date AS DATE) AS show_date, 1 AS n
    UNION ALL
    SELECT show_date + INTERVAL 1 DAY, n + 1 FROM d WHERE n < 7
)
SELECT  d.show_date,
        COUNT(sh.show_id) AS shows
FROM    d
LEFT JOIN screen sc ON sc.theatre_id = @theatre_id
LEFT JOIN shows  sh ON sh.screen_id = sc.screen_id
                   AND sh.start_time >= d.show_date
                   AND sh.start_time <  d.show_date + INTERVAL 1 DAY
GROUP BY d.show_date
ORDER BY d.show_date;
