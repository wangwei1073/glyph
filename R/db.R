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
  # 会话级只读：按驱动选正确的语句（此前对 ODBC 发的是 PG 语法，必失败且被静默吞掉）
  list(con = con, readOnly = .db_set_readonly(con, driver))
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

db_test_connection <- function(opts) {
  t0 <- Sys.time()
  r <- tryCatch(.db_connect_raw(opts), error = function(e) e)
  if (inherits(r, "error")) stop(.db_sanitize(conditionMessage(r), opts))
  on.exit(try(DBI::dbDisconnect(r$con), silent = TRUE), add = TRUE)
  ver <- tryCatch(as.character(DBI::dbGetQuery(r$con, "SELECT version() AS v")$v[1]),
                  error = function(e) NA_character_)
  if (is.na(ver)) ver <- tryCatch(paste(DBI::dbGetInfo(r$con)$db.version %||% ""), error = function(e) "")
  list(ok = TRUE, version = ver, readOnly = r$readOnly,
       warning = if (!r$readOnly) "未能启用会话只读，自定义 SQL 仅受关键字守卫保护" else NULL,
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
    label = as.character(opts$label %||% ""),
    opened = Sys.time()
  )
  list(connId = id, driver = driver,
       readOnly = r$readOnly,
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
         label = c$label, opened = format(c$opened, "%Y-%m-%d %H:%M:%S"))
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
  out <- character(2L * n + 16L)
  j <- 0L
  i <- 1L
  push <- function(s) {
    j <<- j + 1L
    out[j] <<- s
  }
  while (i <= n) {
    c1 <- ch[i]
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
    # /* ... */ 块注释（不按 PG 的嵌套规则吞内容：多暴露只会多拦，不会漏拦）
    if (c1 == "/" && i < n && ch[i + 1L] == "*") {
      # MySQL/MariaDB 的 /*! ... */、/*M! ... */ 是会被执行的注释，
      # 不能当普通注释剥掉；跳过标记后让内容继续参与检查。
      if (hash_mode && i + 3L <= n && ch[i + 2L] == "!") {
        i <- i + 3L
        while (i <= n && grepl("^[0-9]$", ch[i])) i <- i + 1L
        push(" ")
        next
      }
      if (hash_mode && i + 4L <= n && ch[i + 2L] == "M" && ch[i + 3L] == "!") {
        i <- i + 4L
        while (i <= n && grepl("^[0-9]$", ch[i])) i <- i + 1L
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
      la <- i
      while (la <= n && ch[la] %in% c(" ", "\t", "\n", "\r", "\f", "\v")) la <- la + 1L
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
      la <- i
      while (la <= n && ch[la] %in% c(" ", "\t", "\n", "\r", "\f", "\v")) la <- la + 1L
      if (la <= n && ch[la] == "(") {
        push(paste0(" ", paste(qbuf[seq_len(qn)], collapse = ""), " "))
      } else {
        push("``")
      }
      next
    }
    if (dollar_mode && c1 == "$") {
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
  # 名称级守卫之外再挡写操作：WITH ... INSERT / SELECT ... INTO 这类以 SELECT/WITH
  # 开头的变体也必须拦下；下面这些函数能在 SELECT 里产生副作用（读写文件、发通知、
  # 改序列、终止会话等），同样不允许。\b 保证 update_time 之类的列名不误伤。
  kws <- c("into", "outfile", "dumpfile",
           "insert", "update", "delete", "merge", "truncate", "create", "alter", "drop",
           "grant", "revoke", "copy", "call", "exec", "execute", "do", "set", "reset",
           "lock", "vacuum", "analyze", "analyse",
           "setval", "set_config", "nextval", "load_file",
           "pg_read_file", "pg_ls_dir", "pg_stat_file", "pg_read_binary_file",
           "lo_import", "lo_export", "lo_create", "lo_unlink",
           "dblink", "dblink_exec", "pg_terminate_backend", "pg_cancel_backend",
           "pg_reload_conf", "pg_sleep", "pg_notify",
           "pg_advisory_lock", "pg_advisory_xact_lock",
           "pg_advisory_lock_shared", "pg_advisory_xact_lock_shared")
  pat <- paste0("\\b(", paste(kws, collapse = "|"), ")\\b")
  if (grepl(pat, x, ignore.case = TRUE, perl = TRUE)) return("write_or_side_effect")
  NULL
}

.db_clean_sql <- function(sql, driver = NULL) {
  if (!length(sql) || is.na(sql[1])) stop("SQL 为空")
  s <- trimws(as.character(sql)[1])
  if (!nzchar(s)) stop("SQL 为空")
  while (grepl(";\\s*$", s)) s <- trimws(sub(";\\s*$", "", s))
  if (!nzchar(s)) stop("SQL 为空")
  drv <- as.character(driver %||% "")[1]
  modes <- if (identical(drv, "postgres")) "postgres"
           else if (identical(drv, "mysql")) "mysql"
           else if (is.na(drv) || !nzchar(drv)) "generic"
           else c("postgres", "mysql")   # ODBC 等未知方言：两套规则都过一遍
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
    s <- .db_clean_sql(sql, c$driver)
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
    s <- .db_clean_sql(sql, c$driver)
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
