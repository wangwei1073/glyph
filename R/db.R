# Glyph - 远程数据库（P1）：连接 / 浏览 / 只读预览 / 导入
# 安全约定：
#   * 连接对象只存在后端内存，前端只拿 connId；密码不落盘、不回传；
#   * 连接后按驱动设置会话只读（成败记录在连接上，测试连接时会提示）；
#   * 自定义 SQL 先剥掉字符串字面量再查写操作关键字（挡 WITH...INSERT / SELECT INTO
#     这类以 SELECT/WITH 开头的变体），只允许单条 SELECT/WITH；
#   * 关键字守卫是最后一道防线：若会话只读设置失败（如部分 ODBC 后端），
#     前端会在测试连接时收到 readOnly=FALSE 与提示，自定义 SQL 仍可用但仅受关键字守卫保护；
#   * 预览默认 LIMIT 100，导入上限 100 万行。

DB_STATE <- new.env(parent = emptyenv())
DB_STATE$conns <- list()

DB_DRIVERS <- list(
  postgres = list(pkg = "RPostgres", label = "PostgreSQL", port = 5432),
  mysql    = list(pkg = "RMariaDB",  label = "MySQL / MariaDB", port = 3306),
  odbc     = list(pkg = "odbc",      label = "ODBC", port = NULL)
)

db_driver_catalog <- function() {
  lapply(names(DB_DRIVERS), function(id) {
    d <- DB_DRIVERS[[id]]
    list(id = id, label = d$label, pkg = d$pkg, port = d$port,
         installed = requireNamespace(d$pkg, quietly = TRUE),
         version = if (requireNamespace(d$pkg, quietly = TRUE)) as.character(utils::packageVersion(d$pkg)) else NULL)
  })
}

.db_sanitize <- function(msg, opts) {
  msg <- as.character(msg)
  pwd <- as.character(opts$password %||% "")
  # 短密码（1-3 字符）做全局替换会把错误信息里的数字/字母也糟蹋掉；
  # 真实错误信息通常不含密码，只有 >=4 位才做掩码
  if (nzchar(pwd) && nchar(pwd) >= 4) msg <- gsub(pwd, "******", msg, fixed = TRUE)
  msg
}

.db_connect_raw <- function(opts) {
  driver <- as.character(opts$driver %||% "postgres")[1]
  if (!driver %in% names(DB_DRIVERS)) stop("未知驱动：" , driver)
  pkg <- DB_DRIVERS[[driver]]$pkg
  if (!requireNamespace(pkg, quietly = TRUE)) stop(sprintf("%s 驱动未安装：请先安装 %s", driver, pkg))
  pwd <- as.character(opts$password %||% "")
  if (driver == "postgres") {
    args <- list(drv = RPostgres::Postgres(),
                 host = as.character(opts$host %||% "127.0.0.1"),
                 port = as.integer(opts$port %||% 5432),
                 dbname = as.character(opts$dbname %||% ""),
                 user = as.character(opts$user %||% ""),
                 password = pwd,
                 sslmode = as.character(opts$sslmode %||% "prefer"))
    con <- do.call(DBI::dbConnect, args)
  } else if (driver == "mysql") {
    con <- DBI::dbConnect(RMariaDB::MariaDB(),
                          host = as.character(opts$host %||% "127.0.0.1"),
                          port = as.integer(opts$port %||% 3306),
                          dbname = as.character(opts$dbname %||% ""),
                          user = as.character(opts$user %||% ""),
                          password = pwd)
  } else {
    dsn <- as.character(opts$dsn %||% "")
    if (nzchar(dsn)) {
      con <- DBI::dbConnect(odbc::odbc(), dsn = dsn,
                            uid = as.character(opts$user %||% ""), pwd = pwd)
    } else {
      con <- DBI::dbConnect(odbc::odbc(),
                            driver = as.character(opts$driverName %||% ""),
                            server = as.character(opts$host %||% ""),
                            database = as.character(opts$dbname %||% ""),
                            uid = as.character(opts$user %||% ""),
                            pwd = pwd)
    }
  }
  # ODBC 先按驱动自报的后端名称识别真实方言；识别不了才退回双方言严格模式
  dialect <- driver
  if (identical(driver, "odbc")) {
    info0 <- tryCatch(DBI::dbGetInfo(con), error = function(e) list())
    dialect <- .db_odbc_dialect(info0$dbms.name %||% "", info0$driver.name %||% "")
  }
  read_only <- .db_set_readonly(con, driver)
  escapes <- .db_harden_sql_escapes(con, dialect)
  # 会话级只读：按驱动选正确的语句（此前对 ODBC 发的是 PG 语法，必失败且被静默吞掉）
  list(con = con, readOnly = read_only,
       sqlDialect = dialect, sqlEscapesSafe = escapes$safe,
       sqlEscapeDetail = escapes$detail)
}

# 尽量设只读，返回是否成功。失败不阻断连接（表浏览是纯读的），
# 但自定义 SQL 的写风险会相应升高 —— 调用方负责把该状态透出给前端。
.db_set_readonly <- function(con, driver) {
  stmts <- switch(driver,
    mysql    = "SET SESSION TRANSACTION READ ONLY",
    postgres = "SET default_transaction_read_only = on",
    # ODBC 后端方言未知：PG 语法不行再试 MySQL 语法
    c("SET default_transaction_read_only = on", "SET SESSION TRANSACTION READ ONLY"))
  for (s in stmts) {
    ok <- tryCatch({ DBI::dbExecute(con, s); TRUE }, error = function(e) FALSE)
    if (ok) return(TRUE)
  }
  FALSE
}

# 会话转义/引号语义加固 -------------------------------------------------------
# 只读 SQL 词法分析假定：
#   * PostgreSQL: standard_conforming_strings = on（普通 '...' 中反斜杠不是转义）
#   * MySQL/MariaDB: sql_mode 不含 NO_BACKSLASH_ESCAPES 与 ANSI_QUOTES
# 连接建立后主动探测并尝试把会话设回上述语义；若无法确认，连接对象会记下
# sqlEscapesSafe = FALSE，.db_clean_sql 收到该连接上下文时保守拒绝自定义 SQL，
# 而不是用错误的转义假设继续放行。
# 直接风险模式 + MariaDB 复合模式别名（服务器会把 ORACLE/MSSQL/DB2/MAXDB/POSTGRESQL
# 等重新展开出 ANSI_QUOTES；只剥离 ANSI_QUOTES 字面量不够）。
.db_mysql_risky_modes <- c(
  "NO_BACKSLASH_ESCAPES", "ANSI_QUOTES",
  "ANSI", "ORACLE", "MSSQL", "DB2", "MAXDB", "POSTGRESQL")

.db_mysql_mode_tokens <- function(mode) {
  if (is.null(mode) || !length(mode) || is.na(mode[1])) return(character(0))
  parts <- trimws(strsplit(as.character(mode[1]), ",", fixed = TRUE)[[1]])
  parts[nzchar(parts) & grepl("^[A-Za-z0-9_]+$", parts)]
}

.db_mysql_mode_risky <- function(mode) {
  any(toupper(.db_mysql_mode_tokens(mode)) %in% .db_mysql_risky_modes)
}

.db_filter_mysql_sql_mode <- function(mode) {
  parts <- .db_mysql_mode_tokens(mode)
  paste(parts[!toupper(parts) %in% .db_mysql_risky_modes], collapse = ",")
}

.db_odbc_dialect <- function(dbms = "", driver_name = "") {
  x <- tolower(paste(as.character(dbms %||% "")[1], as.character(driver_name %||% "")[1]))
  if (grepl("postgres|postgresql|psql", x)) return("postgres")
  if (grepl("mysql|mariadb", x)) return("mysql")
  if (grepl("sqlite", x)) return("sqlite")
  if (grepl("sql ?server|mssql|tsql", x)) return("sqlserver")
  "odbc"
}

.db_harden_sql_escapes <- function(con, dialect) {
  if (identical(dialect, "postgres")) {
    ok <- tryCatch({ DBI::dbExecute(con, "SET standard_conforming_strings = on"); TRUE },
                   error = function(e) FALSE)
    if (!ok) return(list(safe = FALSE, detail = "SET standard_conforming_strings = on failed"))
    v <- tryCatch(as.character(DBI::dbGetQuery(con, "SHOW standard_conforming_strings")[[1]][1]),
                  error = function(e) NA_character_)
    safe <- length(v) == 1L && !is.na(v) && identical(tolower(trimws(v)), "on")
    return(list(safe = safe, detail = paste0("standard_conforming_strings=", v)))
  }
  if (identical(dialect, "mysql")) {
    cur <- tryCatch(as.character(DBI::dbGetQuery(con, "SELECT @@SESSION.sql_mode AS m")$m[1]),
                    error = function(e) NA_character_)
    if (length(cur) != 1L || is.na(cur)) {
      return(list(safe = FALSE, detail = "cannot read @@SESSION.sql_mode"))
    }
    if (.db_mysql_mode_risky(cur)) {
      safe_mode <- .db_filter_mysql_sql_mode(cur)
      ok <- tryCatch({
        DBI::dbExecute(con, sprintf("SET SESSION sql_mode = '%s'", safe_mode))
        TRUE
      }, error = function(e) FALSE)
      if (!ok) return(list(safe = FALSE, detail = "cannot reset unsafe sql_mode"))
      cur <- tryCatch(as.character(DBI::dbGetQuery(con, "SELECT @@SESSION.sql_mode AS m")$m[1]),
                      error = function(e) NA_character_)
    }
    safe <- length(cur) == 1L && !is.na(cur) && !.db_mysql_mode_risky(cur)
    return(list(safe = safe, detail = paste0("sql_mode=", paste(cur, collapse = ""))))
  }
  list(safe = NA, detail = "dialect unknown; escape semantics cannot be verified")
}

db_test_connection <- function(opts) {
  t0 <- Sys.time()
  r <- tryCatch(.db_connect_raw(opts), error = function(e) e)
  if (inherits(r, "error")) stop(.db_sanitize(conditionMessage(r), opts))
  on.exit(try(DBI::dbDisconnect(r$con), silent = TRUE), add = TRUE)
  ver <- tryCatch(as.character(DBI::dbGetQuery(r$con, "SELECT version() AS v")$v[1]),
                  error = function(e) NA_character_)
  if (is.na(ver)) ver <- tryCatch(paste(DBI::dbGetInfo(r$con)$db.version %||% ""), error = function(e) "")
  warns <- character(0)
  if (!isTRUE(r$readOnly)) {
    warns <- c(warns, "未能启用会话只读，自定义 SQL 仅受关键字守卫保护")
  }
  if (identical(r$sqlEscapesSafe, FALSE)) {
    warns <- c(warns, sprintf(paste0("未能确认/加固会话 SQL 转义模式（%s），",
                                     "自定义 SQL 将被保守拒绝"),
                              as.character(r$sqlEscapeDetail %||% "unknown")))
  }
  list(ok = TRUE, version = ver, readOnly = r$readOnly,
       sqlDialect = r$sqlDialect %||% (opts$driver %||% ""),
       sqlEscapesSafe = r$sqlEscapesSafe %||% NA,
       sqlEscapeDetail = r$sqlEscapeDetail %||% "",
       warning = if (length(warns)) paste(warns, collapse = "；") else NULL,
       elapsedMs = round(as.numeric(difftime(Sys.time(), t0, units = "secs")) * 1000))
}

db_connect <- function(opts) {
  r <- tryCatch(.db_connect_raw(opts), error = function(e) e)
  if (inherits(r, "error")) stop(.db_sanitize(conditionMessage(r), opts))
  # 同参数重复连接：先断旧条目（连接只在内存里堆积，长会话会越积越多）
  driver <- as.character(opts$driver %||% "")
  host <- as.character(opts$host %||% "")
  dbname <- as.character(opts$dbname %||% "")
  user <- as.character(opts$user %||% "")
  for (cid in names(DB_STATE$conns)) {
    c0 <- DB_STATE$conns[[cid]]
    if (identical(c0$driver, driver) && identical(c0$host, host) &&
        identical(c0$dbname, dbname) && identical(c0$user, user)) {
      try(DBI::dbDisconnect(c0$con), silent = TRUE)
      DB_STATE$conns[[cid]] <- NULL
    }
  }
  # 数量上限：超出时断开最早建立的（list 保持插入序，names()[1] 即最旧）
  while (length(DB_STATE$conns) >= 8) {
    old_id <- names(DB_STATE$conns)[1]
    try(DBI::dbDisconnect(DB_STATE$conns[[old_id]]$con), silent = TRUE)
    DB_STATE$conns[[old_id]] <- NULL
  }
  id <- paste0("db-", sprintf("%08x", as.integer(stats::runif(1, 1, 2^31 - 1))))
  info <- tryCatch(DBI::dbGetInfo(r$con), error = function(e) list())
  DB_STATE$conns[[id]] <- list(
    id = id, con = r$con, readOnly = r$readOnly,
    driver = driver, host = host, dbname = dbname, user = user,
    sqlDialect = r$sqlDialect %||% driver,
    sqlEscapesSafe = r$sqlEscapesSafe,
    sqlEscapeDetail = r$sqlEscapeDetail %||% "",
    label = as.character(opts$label %||% ""),
    opened = Sys.time()
  )
  list(connId = id, driver = driver,
       readOnly = r$readOnly,
       sqlDialect = r$sqlDialect %||% driver,
       sqlEscapesSafe = r$sqlEscapesSafe %||% NA,
       sqlEscapeDetail = r$sqlEscapeDetail %||% "",
       version = as.character(info$db.version %||% ""),
       host = host, dbname = dbname)
}

.db_conn <- function(conn_id) {
  c <- DB_STATE$conns[[as.character(conn_id)[1]]]
  if (is.null(c)) stop("连接不存在或已断开")
  c
}

db_disconnect <- function(conn_id) {
  c <- DB_STATE$conns[[as.character(conn_id)[1]]]
  if (!is.null(c)) {
    try(DBI::dbDisconnect(c$con), silent = TRUE)
    DB_STATE$conns[[as.character(conn_id)[1]]] <- NULL
  }
  invisible(TRUE)
}

db_connections <- function() {
  lapply(DB_STATE$conns, function(c) {
    list(connId = c$id, driver = c$driver, host = c$host, dbname = c$dbname,
         label = c$label, opened = format(c$opened, "%Y-%m-%d %H:%M:%S"),
         sqlDialect = c$sqlDialect %||% c$driver,
         sqlEscapesSafe = c$sqlEscapesSafe %||% NA,
         sqlEscapeDetail = c$sqlEscapeDetail %||% "")
  })
}

.db_ident <- function(driver, x) {
  x <- as.character(x)[1]
  if (driver == "mysql") paste0("`", gsub("`", "``", x), "`")
  else paste0('"', gsub('"', '""', x), '"')
}

.db_table_ref <- function(driver, schema, table) {
  if (nzchar(schema %||% "")) paste(.db_ident(driver, schema), .db_ident(driver, table), sep = ".")
  else .db_ident(driver, table)
}

db_tables <- function(conn_id) {
  c <- .db_conn(conn_id)
  driver <- c$driver
  if (driver == "postgres") {
    # information_schema.tables 没有 table_rows 列（那是 MySQL 的非标准列，PG 上必然报错）；
    # PG 的行数估计在 pg_class.reltuples —— 直接查系统目录，表和视图一并返回
    q <- paste0(
      "SELECT n.nspname AS schema, c.relname AS name, ",
      "CASE c.relkind WHEN 'r' THEN 'BASE TABLE' WHEN 'p' THEN 'BASE TABLE' ",
      "WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'VIEW' ELSE 'OTHER' END AS type, ",
      "GREATEST(c.reltuples::bigint, 0) AS rows ",
      "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace ",
      "WHERE n.nspname NOT IN ('pg_catalog','information_schema') ",
      "AND c.relkind IN ('r','p','v','m') ",
      "ORDER BY n.nspname, c.relname")
  } else if (driver == "mysql") {
    # MySQL 里 schema / rows 都是保留字，别名必须加反引号，否则 1064 语法错误
    q <- paste0("SELECT table_schema AS `schema`, table_name AS `name`, ",
                "table_type AS `type`, COALESCE(table_rows, 0) AS `rows` ",
                "FROM information_schema.tables ",
                "WHERE table_schema = DATABASE() ORDER BY table_name")
  } else {
    tabs <- tryCatch(DBI::dbListTables(c$con), error = function(e) character(0))
    return(lapply(tabs, function(t) list(schema = "", name = t, type = "TABLE", rows = NULL)))
  }
  df <- tryCatch(DBI::dbGetQuery(c$con, q), error = function(e) e)
  if (inherits(df, "error")) stop(.db_sanitize(conditionMessage(df), list()))
  lapply(seq_len(nrow(df)), function(i) {
    list(schema = as.character(df$schema[i]), name = as.character(df$name[i]),
         type = as.character(df$type[i]), rows = as.numeric(df$rows[i]))
  })
}

# PostgreSQL Unicode 转义标识符 U&"..." 的内容解码（纯函数，便于单测）。
# 规则：escape 默认为反斜杠；\XXXX（4 位）或 \+XXXXXX（6 位）十六进制码点；
# 重复 escape 表示 escape 字符本身；代理对（高+低）合并；非法转义保守停止。
.db_pg_unicode_escape_decode <- function(chars, escape = "\\") {
  if (!length(chars)) return("")
  if (length(escape) != 1L || is.na(escape) || !nzchar(escape)) {
    stop("U& 标识符的转义字符无效")
  }
  is_hex <- function(z) !is.na(z) && grepl("^[0-9A-Fa-f]$", z)
  hex_value <- function(v) strtoi(paste(v, collapse = ""), 16L)
  out <- character(0)
  i <- 1L
  n <- length(chars)
  while (i <= n) {
    if (!identical(chars[i], escape)) {
      out <- c(out, chars[i])
      i <- i + 1L
      next
    }
    if (i == n) stop("U& 标识符的 Unicode 转义不完整")
    nx <- chars[i + 1L]
    if (identical(nx, escape)) {
      out <- c(out, escape)
      i <- i + 2L
      next
    }
    if (identical(nx, "+")) {
      if (i + 7L > n) stop("U& 标识符的六位 Unicode 转义不完整")
      dig <- chars[(i + 2L):(i + 7L)]
      if (!all(vapply(dig, is_hex, logical(1)))) stop("U& 标识符的 Unicode 转义含非十六进制字符")
      cp <- hex_value(dig)
      i <- i + 8L
    } else {
      if (i + 4L > n) stop("U& 标识符的四位 Unicode 转义不完整")
      dig <- chars[(i + 1L):(i + 4L)]
      if (!all(vapply(dig, is_hex, logical(1)))) stop("U& 标识符的 Unicode 转义含非十六进制字符")
      cp <- hex_value(dig)
      i <- i + 5L
    }
    # 代理对：高代理后必须紧跟低代理转义
    if (cp >= 0xD800 && cp <= 0xDBFF) {
      if (i + 4L > n || !identical(chars[i], escape)) stop("U& 标识符的高代理项后缺少低代理项")
      low_dig <- chars[(i + 1L):(i + 4L)]
      if (!all(vapply(low_dig, is_hex, logical(1)))) stop("U& 标识符的 Unicode 转义含非十六进制字符")
      low <- hex_value(low_dig)
      if (low < 0xDC00 || low > 0xDFFF) stop("U& 标识符的代理对无效")
      cp <- 0x10000 + (cp - 0xD800) * 1024 + (low - 0xDC00)
      i <- i + 5L
    } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
      stop("U& 标识符出现孤立低代理项")
    }
    if (is.na(cp) || cp <= 0 || cp > 0x10FFFF) stop("U& 标识符的 Unicode 码点超出范围")
    out <- c(out, intToUtf8(cp))
  }
  paste(out, collapse = "")
}

# 只读 SQL 守卫（P2-4）
# 只凭关键字/正则无法安全剥字面量：MySQL 单引号内支持反斜杠转义（\'），
# PG 支持 E'...' 与 $tag$...$tag$。这里按字符扫描，把字符串字面量、引号标识符
# 和注释替换成占位符，只留下真正可执行的 SQL 文本再检查。
#   postgres: '' 与 E'...' 的反斜杠转义、$tag$ 字符串、"" 标识符、-- 与 /* */
#   mysql:    单/双引号内反斜杠与重复引号转义、`...` 标识符、-- (后接空白)、#、/* */
#   generic:  方言未知时同时用两套规则检查，宁严勿漏
.db_sql_outside <- function(sql, mode = c("generic", "postgres", "mysql")) {
  mode <- match.arg(mode)
  ch <- strsplit(enc2utf8(as.character(sql)[1]), "", fixed = TRUE)[[1]]
  n <- length(ch)
  if (!n) return("")
  bs_mode <- mode %in% c("mysql", "generic")
  dollar_mode <- mode %in% c("postgres", "generic")
  hash_mode <- mode %in% c("mysql", "generic")
  backtick_mode <- mode %in% c("mysql", "generic")
  dash_requires_ws <- identical(mode, "mysql")
  ws_chars <- c(" ", "\t", "\n", "\r", "\f", "\v")
  out <- character(2L * n + 16L)
  j <- 0L
  i <- 1L
  push <- function(s) {
    j <<- j + 1L
    out[j] <<- s
  }
  # 引号标识符后是否为函数调用：跳过空白与注释后再看 '('。
  # PG 的块注释可嵌套；-- 在 MySQL 需后接空白才算注释，与主扫描一致。
  skip_trivia <- function(k) {
    repeat {
      while (k <= n && ch[k] %in% ws_chars) k <- k + 1L
      if (k > n) break
      if (ch[k] == "-" && k < n && ch[k + 1L] == "-" &&
          (!dash_requires_ws || k + 2L > n || ch[k + 2L] %in% ws_chars)) {
        k <- k + 2L
        while (k <= n && !ch[k] %in% c("\n", "\r")) k <- k + 1L
        next
      }
      if (hash_mode && ch[k] == "#") {
        k <- k + 1L
        while (k <= n && !ch[k] %in% c("\n", "\r")) k <- k + 1L
        next
      }
      if (ch[k] == "/" && k < n && ch[k + 1L] == "*") {
        k <- k + 2L
        if (identical(mode, "postgres")) {
          depth <- 1L
          while (k <= n && depth > 0L) {
            if (ch[k] == "/" && k < n && ch[k + 1L] == "*") {
              depth <- depth + 1L; k <- k + 2L; next
            }
            if (ch[k] == "*" && k < n && ch[k + 1L] == "/") {
              depth <- depth - 1L; k <- k + 2L; next
            }
            k <- k + 1L
          }
        } else {
          while (k <= n) {
            if (ch[k] == "*" && k < n && ch[k + 1L] == "/") { k <- k + 2L; break }
            k <- k + 1L
          }
        }
        next
      }
      break
    }
    k
  }
  # PG 词法：$tag$ 紧跟在标识符延续字符之后时属于标识符/关键字的一部分，
  # 不开启 dollar-quoted 字符串（否则 a$x$ ... $x$ 会被误吞）。
  prev_is_ident <- function(k) {
    if (k <= 1L) return(FALSE)
    p <- ch[k - 1L]
    if (grepl("^[A-Za-z0-9_$]$", p)) return(TRUE)
    cp <- suppressWarnings(utf8ToInt(p)[1])
    !is.na(cp) && cp > 127L
  }
  # PG Unicode 转义标识符 U&"..." [UESCAPE 'c']：
  # 先按服务端转义规则解码标识符内容；仅当解码后的名字作为函数被调用
  # （跳过空白/注释后紧跟 '('）才把解码名暴露给副作用函数检查。
  # 普通列名/别名（即便解码后形似危险函数名）不含 '(' 时仍按引号标识符剥掉。
  pg_unicode_at <- function(k) {
    dollar_mode && (mode %in% c("postgres", "generic")) &&
      k + 2L <= n && (ch[k] %in% c("U", "u")) && ch[k + 1L] == "&" &&
      ch[k + 2L] == '"' && !prev_is_ident(k)
  }
  parse_pg_unicode_ident <- function(k) {
    j <- k + 3L
    closed <- FALSE
    qbuf <- character(n)
    qn <- 0L
    while (j <= n) {
      if (ch[j] == '"') {
        if (j < n && ch[j + 1L] == '"') {
          qn <- qn + 1L; qbuf[qn] <- '"'
          j <- j + 2L
          next
        }
        j <- j + 1L
        closed <- TRUE
        break
      }
      qn <- qn + 1L
      qbuf[qn] <- ch[j]
      j <- j + 1L
    }
    if (!closed) stop("SQL U& 标识符未闭合")
    esc <- "\\"
    after <- j
    p <- skip_trivia(j)
    if (p + 6L <= n &&
        identical(tolower(paste(ch[p:(p + 6L)], collapse = "")), "uescape") &&
        (p + 7L > n || !grepl("^[A-Za-z0-9_$]$", ch[p + 7L]))) {
      q <- skip_trivia(p + 7L)
      if (q + 2L > n || ch[q] != "'" || ch[q + 2L] != "'" || identical(ch[q + 1L], "'")) {
        stop("SQL U& 标识符的 UESCAPE 子句无效")
      }
      esc <- ch[q + 1L]
      if (grepl("^[0-9A-Fa-f+]$", esc) || esc %in% c("'", "\"") || esc %in% ws_chars) {
        stop("SQL U& 标识符的 UESCAPE 转义字符无效")
      }
      after <- q + 3L
    }
    decoded <- .db_pg_unicode_escape_decode(qbuf[seq_len(qn)], esc)
    list(name = decoded, after = after)
  }
  exec_comment_open <- FALSE
  while (i <= n) {
    c1 <- ch[i]
    # MySQL/MariaDB 可执行注释 /*! ... */ 的结束标记按空白处理：
    # 内容仍逐字符参与守卫检查，但 "sleep/*!50000*/ (1)" 这类
    # 空版本注释隔开函数名与 '(' 的调用不能被 */ 原始字符打断匹配。
    if (hash_mode && exec_comment_open && c1 == "*" && i < n && ch[i + 1L] == "/") {
      push(" ")
      i <- i + 2L
      exec_comment_open <- FALSE
      next
    }
    if (pg_unicode_at(i)) {
      parsed <- parse_pg_unicode_ident(i)
      i <- parsed$after
      la <- skip_trivia(i)
      if (la <= n && ch[la] == "(") {
        push(paste0(" ", parsed$name, " "))
      } else {
        push('""')
      }
      next
    }
    # -- 行注释（MySQL 要求 -- 后接空白/控制字符才算注释）
    if (c1 == "-" && i < n && ch[i + 1L] == "-" &&
        (!dash_requires_ws || i + 2L > n || ch[i + 2L] %in% c(" ", "\t", "\n", "\r", "\f", "\v"))) {
      i <- i + 2L
      while (i <= n && !ch[i] %in% c("\n", "\r")) i <- i + 1L
      push(" ")
      next
    }
    if (hash_mode && c1 == "#") {
      while (i <= n && !ch[i] %in% c("\n", "\r")) i <- i + 1L
      push(" ")
      next
    }
    # /* ... */ 块注释：PG 按嵌套规则计深度；MySQL 到第一个 */ 结束。
    # 未知方言（generic）若遇到嵌套开头则保守拒绝，避免按错误方言吞掉可执行文本。
    if (c1 == "/" && i < n && ch[i + 1L] == "*") {
      # MySQL/MariaDB 的 /*! ... */、/*M! ... */ 是会被执行的注释，
      # 不能当普通注释剥掉；跳过标记后让内容继续参与检查。
      if (hash_mode && i + 3L <= n && ch[i + 2L] == "!") {
        i <- i + 3L
        while (i <= n && grepl("^[0-9]$", ch[i])) i <- i + 1L
        exec_comment_open <- TRUE
        push(" ")
        next
      }
      if (hash_mode && i + 4L <= n && ch[i + 2L] == "M" && ch[i + 3L] == "!") {
        i <- i + 4L
        while (i <= n && grepl("^[0-9]$", ch[i])) i <- i + 1L
        exec_comment_open <- TRUE
        push(" ")
        next
      }
      if (identical(mode, "postgres")) {
        depth <- 1L
        i <- i + 2L
        while (i <= n && depth > 0L) {
          if (ch[i] == "/" && i < n && ch[i + 1L] == "*") {
            depth <- depth + 1L; i <- i + 2L; next
          }
          if (ch[i] == "*" && i < n && ch[i + 1L] == "/") {
            depth <- depth - 1L; i <- i + 2L; next
          }
          i <- i + 1L
        }
        push(" ")
        next
      }
      if (identical(mode, "generic")) {
        depth <- 1L
        i <- i + 2L
        while (i <= n && depth > 0L) {
          if (ch[i] == "/" && i < n && ch[i + 1L] == "*") {
            stop("未知方言下无法安全解析嵌套块注释；请使用明确的数据库驱动")
          }
          if (ch[i] == "*" && i < n && ch[i + 1L] == "/") {
            depth <- depth - 1L; i <- i + 2L; next
          }
          i <- i + 1L
        }
        push(" ")
        next
      }
      i <- i + 2L
      while (i <= n) {
        if (ch[i] == "*" && i < n && ch[i + 1L] == "/") {
          i <- i + 2L
          break
        }
        i <- i + 1L
      }
      push(" ")
      next
    }
    if (c1 == "'") {
      esc <- bs_mode
      if (!esc && i > 1L && ch[i - 1L] %in% c("E", "e") &&
          (i == 2L || !grepl("^[A-Za-z0-9_$]$", ch[i - 2L]))) esc <- TRUE
      i <- i + 1L
      closed <- FALSE
      while (i <= n) {
        if (esc && ch[i] == "\\") {
          i <- i + 2L
          next
        }
        if (ch[i] == "'") {
          if (i < n && ch[i + 1L] == "'") {
            i <- i + 2L
            next
          }
          i <- i + 1L
          closed <- TRUE
          break
        }
        i <- i + 1L
      }
      if (!closed) stop("SQL 字符串字面量未闭合")
      push("''")
      next
    }
    if (c1 == '"') {
      i <- i + 1L
      closed <- FALSE
      qbuf <- character(n)
      qn <- 0L
      while (i <= n) {
        if (bs_mode && ch[i] == "\\") {
          if (i < n) { qn <- qn + 1L; qbuf[qn] <- ch[i + 1L] }
          i <- i + 2L
          next
        }
        if (ch[i] == '"') {
          if (i < n && ch[i + 1L] == '"') {
            qn <- qn + 1L; qbuf[qn] <- '"'
            i <- i + 2L
            next
          }
          i <- i + 1L
          closed <- TRUE
          break
        }
        qn <- qn + 1L
        qbuf[qn] <- ch[i]
        i <- i + 1L
      }
      if (!closed) stop("SQL 标识符/字符串未闭合")
      # 引号标识符一般剥掉避免关键字误伤；但 "pg_read_file"(...) 这种引用
      # 合法函数名的写法不能借引号绕过副作用函数黑名单。
      # 名称与 '(' 之间按服务端规则允许空白与注释，必须一并跳过后再判断。
      la <- skip_trivia(i)
      if (la <= n && ch[la] == "(") {
        push(paste0(" ", paste(qbuf[seq_len(qn)], collapse = ""), " "))
      } else {
        push('""')
      }
      next
    }
    if (backtick_mode && c1 == "`") {
      i <- i + 1L
      closed <- FALSE
      qbuf <- character(n)
      qn <- 0L
      while (i <= n) {
        if (ch[i] == "`") {
          if (i < n && ch[i + 1L] == "`") {
            qn <- qn + 1L; qbuf[qn] <- "`"
            i <- i + 2L
            next
          }
          i <- i + 1L
          closed <- TRUE
          break
        }
        qn <- qn + 1L
        qbuf[qn] <- ch[i]
        i <- i + 1L
      }
      if (!closed) stop("SQL 标识符未闭合")
      la <- skip_trivia(i)
      if (la <= n && ch[la] == "(") {
        push(paste0(" ", paste(qbuf[seq_len(qn)], collapse = ""), " "))
      } else {
        push("``")
      }
      next
    }
    if (dollar_mode && c1 == "$" && !prev_is_ident(i)) {
      k <- i + 1L
      tag <- NULL
      if (k <= n && ch[k] == "$") {
        tag <- c("$", "$")
        after <- k + 1L
      } else if (k <= n && grepl("^[A-Za-z_]$", ch[k])) {
        k <- k + 1L
        while (k <= n && grepl("^[A-Za-z0-9_]$", ch[k])) k <- k + 1L
        if (k <= n && ch[k] == "$") {
          tag <- c("$", ch[(i + 1L):(k - 1L)], "$")
          after <- k + 1L
        }
      }
      if (!is.null(tag)) {
        tl <- length(tag)
        found <- NA_integer_
        k <- after
        while (k + tl - 1L <= n) {
          if (ch[k] == "$" && all(ch[k:(k + tl - 1L)] == tag)) {
            found <- k
            break
          }
          k <- k + 1L
        }
        if (is.na(found)) stop("SQL dollar-quoted 字符串未闭合")
        i <- found + tl
        push("''")
        next
      }
    }
    push(c1)
    i <- i + 1L
  }
  paste(out[seq_len(j)], collapse = "")
}

.db_sql_guard_reason <- function(stripped) {
  x <- trimws(stripped)
  if (endsWith(x, ";")) x <- trimws(sub(";\\s*$", "", x))
  if (!nzchar(x) || !grepl("^\\s*(select|with)\\b", x, ignore.case = TRUE)) return("only_select")
  if (grepl(";", x, fixed = TRUE)) return("multi_statement")
  # 1) SQL 关键字：WITH ... INSERT / SELECT ... INTO 这类写/DDL 变体，无论出现在
  #    何处都拒绝。\b 保证 update_time / created_at 等列名不误伤。
  kws <- c("into", "outfile", "dumpfile",
           "insert", "update", "delete", "merge", "truncate", "create", "alter", "drop",
           "grant", "revoke", "copy", "call", "exec", "execute", "do", "set", "reset",
           "lock", "vacuum", "analyze", "analyse")
  pat_kw <- paste0("\\b(", paste(kws, collapse = "|"), ")\\b")
  if (grepl(pat_kw, x, ignore.case = TRUE, perl = TRUE)) return("write_or_side_effect")
  # 2) 副作用/动态执行函数：只有解析后的函数名后接 '('（中间可隔空白/已被剥成
  #    空格的注释）才算调用；同名普通列（sleep、readfile、benchmark、dblink_id、
  #    pg_ls_count、release_lock ...）没有 '(' 不误杀。
  funcs <- c(
    "setval", "set_config", "nextval", "load_file",
    # PostgreSQL：服务端文件/目录、大对象、动态 SQL、WAL/备份/复制管理、统计重置、
    # 后台进程信号、通知/咨询锁/睡眠、adminpack、postgres_fdw 与 dblink 扩展
    "pg_read_file", "pg_read_binary_file", "pg_stat_file", "pg_ls_[a-z0-9_]+",
    "lo_import", "lo_export", "lo_create", "lo_unlink", "lo_from_bytea", "lo_put",
    "lo_open", "lo_close", "lo_truncate", "lo_truncate64", "lo_lseek", "lo_lseek64",
    "lo_tell", "lo_tell64", "lowrite", "loread",
    "query_to_xml[a-z0-9_]*",
    "dblink[a-z0-9_]*",
    "pg_terminate_backend", "pg_cancel_backend", "pg_reload_conf", "pg_notify",
    "pg_(try_)?advisory_[a-z0-9_]+", "pg_sleep[a-z0-9_]*",
    "pg_rotate_logfile", "pg_log_backend_memory_contexts", "pg_export_snapshot",
    "pg_promote", "pg_switch_wal", "pg_create_restore_point",
    "pg_start_backup", "pg_stop_backup", "pg_backup_(start|stop)",
    "pg_wal_replay_(pause|resume)", "pg_log_standby_snapshot",
    "pg_replication_origin_[a-z0-9_]+", "pg_replication_slot_[a-z0-9_]+",
    "pg_create_(physical|logical)_replication_slot", "pg_drop_replication_slot",
    "pg_copy_(physical|logical)_replication_slot", "pg_sync_replication_slots",
    "pg_logical_emit_message", "pg_logical_slot_get_[a-z0-9_]+",
    # 统计重置（含 pg_stat_statements_reset / 扩展 *_reset 全族）与强制刷写
    "pg_stat[a-z0-9_]*reset[a-z0-9_]*", "pg_stat_force_next_flush",
    "postgres_fdw_disconnect[a-z0-9_]*",
    "brin_summarize_new_values", "brin_summarize_range", "gin_clean_pending_list",
    "pg_file_(write|rename|unlink)", "pg_logdir_ls", "pg_import_system_collations",
    # MySQL/MariaDB：睡眠/基准测试、命名锁、主从等待、GTID 等待、可加载 UDF
    "sleep", "benchmark", "get_lock", "release_lock", "release_all_locks",
    "is_free_lock", "is_used_lock", "master_pos_wait", "source_pos_wait",
    "master_gtid_wait", "source_gtid_wait",
    "wait_for_executed_gtid_set", "wait_until_sql_thread_after_gtids",
    "service_get_write_locks", "service_release_locks",
    "sys_exec", "sys_eval", "sys_bineval", "sys_set", "sys_get",
    # ODBC 其他后端：SQLite 扩展加载 / 文件 / eval / zipfile、SQL Server 远程行集
    "load_extension", "readfile", "writefile", "openrowset", "opendatasource",
    "openquery", "fts3_tokenizer", "eval", "zipfile[a-z0-9_]*")
  pat_fn <- paste0("\\b(", paste(funcs, collapse = "|"), ")\\b\\s*\\(")
  if (grepl(pat_fn, x, ignore.case = TRUE, perl = TRUE)) return("write_or_side_effect")
  NULL
}

.db_clean_sql <- function(sql, driver = NULL) {
  if (!length(sql) || is.na(sql[1])) stop("SQL 为空")
  s <- trimws(as.character(sql)[1])
  if (!nzchar(s)) stop("SQL 为空")
  while (grepl(";\\s*$", s)) s <- trimws(sub(";\\s*$", "", s))
  if (!nzchar(s)) stop("SQL 为空")
  ctx <- if (is.list(driver)) driver else NULL
  drv <- if (!is.null(ctx)) as.character(ctx$driver %||% "")[1]
         else as.character(driver %||% "")[1]
  target <- if (!is.null(ctx)) as.character(ctx$sqlDialect %||% drv)[1] else drv
  # 真实连接上下文：词法假定无法落实（会话转义语义与默认不符且改不回来）时保守拒绝，
  # 不拿错误的转义假设当防线。直接以字符串驱动名调用（测试/兼容）沿用默认语义。
  if (!is.null(ctx) && identical(ctx$sqlEscapesSafe, FALSE) &&
      target %in% c("postgres", "mysql")) {
    stop(sprintf("无法确认会话的 SQL 转义/引号语义安全（%s），已拒绝自定义 SQL",
                 as.character(ctx$sqlEscapeDetail %||% target)[1]))
  }
  modes <- if (identical(target, "postgres")) "postgres"
           else if (identical(target, "mysql")) "mysql"
           else if (is.na(target) || !nzchar(target)) "generic"
           else c("postgres", "mysql")   # 方言仍未识别（或历史 odbc 字符串）：两套规则都过一遍
  bad <- Filter(Negate(is.null),
                lapply(modes, function(m) .db_sql_guard_reason(.db_sql_outside(s, m))))
  if (length(bad)) {
    codes <- unique(unlist(bad, use.names = FALSE))
    if ("only_select" %in% codes) stop("只允许 SELECT / WITH 查询")
    if ("multi_statement" %in% codes) stop("只允许单条 SELECT 查询（不要包含分号）")
    stop("只读查询：不允许包含写操作、DDL 或带副作用的函数")
  }
  s
}

db_preview <- function(conn_id, schema = "", table = "", sql = "", limit = 100) {
  c <- .db_conn(conn_id)
  limit <- max(1L, min(as.integer(limit %||% 100), 1000L))
  if (nzchar(sql %||% "")) {
    s <- .db_clean_sql(sql, c)
    q <- sprintf("SELECT * FROM (%s) glyph_sub LIMIT %d", s, limit)
  } else {
    if (!nzchar(table %||% "")) stop("缺少表名或 SQL")
    q <- sprintf("SELECT * FROM %s LIMIT %d",
                 .db_table_ref(c$driver, schema, table), limit)
  }
  df <- tryCatch(DBI::dbGetQuery(c$con, q), error = function(e) e)
  if (inherits(df, "error")) stop(.db_sanitize(conditionMessage(df), list()))
  list(columns = import_columns(df), rows = import_rows(df, nrow(df)),
       stats = lapply(df, .import_col_stats), previewRows = nrow(df),
       readOnly = c$readOnly %||% TRUE,
       sql = if (nzchar(sql %||% "")) sql else q)
}

db_import <- function(conn_id, schema = "", table = "", sql = "", label = NULL, limit = 1000000L) {
  c <- .db_conn(conn_id)
  limit <- max(1L, min(as.integer(limit %||% 1000000L), 1000000L))
  if (nzchar(sql %||% "")) {
    s <- .db_clean_sql(sql, c)
    q <- sprintf("SELECT * FROM (%s) glyph_sub LIMIT %d", s, limit)
    table_name <- ""
  } else {
    if (!nzchar(table %||% "")) stop("缺少表名或 SQL")
    q <- sprintf("SELECT * FROM %s LIMIT %d",
                 .db_table_ref(c$driver, schema, table), limit)
    table_name <- as.character(table)
  }
  df <- tryCatch(DBI::dbGetQuery(c$con, q), error = function(e) e)
  if (inherits(df, "error")) stop(.db_sanitize(conditionMessage(df), list()))
  df <- ggspec_with_rid(df)
  origin <- list(kind = "db", driver = c$driver, host = c$host, database = c$dbname,
                 schema = as.character(schema %||% ""), table = table_name,
                 # 旧实现只存查询长度（同长度的不同查询"哈希"相同，纯误导）；
                 # 改存长度 + 去空白后的前 60 字符，足以辨认来源查询
                 sqlHash = if (nzchar(sql %||% ""))
                   substr(paste0("q-", nchar(sql), ":", gsub("\\s+", " ", trimws(sql))), 1, 80)
                 else NULL,
                 importedAt = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ"))
  id <- DataStore$add(df, label %||% table_name %||% "查询结果", origin = origin)
  list(id = id, info = DataStore$info(id), columns = import_columns(df))
}
