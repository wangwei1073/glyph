# 远程数据库（P1）：SQL 守卫 / 标识符 / 驱动清单 / 错误脱敏
# 运行: Rscript tests/test_db_p1.R
# 说明：不依赖真实数据库服务器；连接成功路径需在本地/远程实例上手工验证。

if (.Platform$OS.type == "windows") {
  ok <- tryCatch(nzchar(Sys.setlocale("LC_CTYPE", ".UTF-8")), error = function(e) FALSE)
  if (!ok) try(Sys.setlocale("LC_CTYPE", "Chinese (Simplified)_China.utf8"), silent = TRUE)
}
options(warn = 1)
for (f in sort(list.files(file.path(getwd(), "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f, encoding = "UTF-8")
}
suppressPackageStartupMessages(library(ggplot2))

pass <- 0; fail <- 0
ok <- function(label, cond) {
  if (isTRUE(cond)) { cat("[OK]", label, "\n"); pass <<- pass + 1 }
  else { cat("[FAIL]", label, "\n"); fail <<- fail + 1 }
}

## ---- SQL 守卫 ----
ok("SELECT 通过", identical(.db_clean_sql("select 1"), "select 1"))
ok("WITH 通过", grepl("^with", .db_clean_sql("WITH x AS (SELECT 1) SELECT * FROM x"),
                      ignore.case = TRUE))
ok("去掉末尾分号", identical(.db_clean_sql("select 1;  "), "select 1"))
err1 <- tryCatch(.db_clean_sql("drop table t"), error = function(e) e)
ok("拒绝 DROP", inherits(err1, "error"))
err2 <- tryCatch(.db_clean_sql("select 1; select 2"), error = function(e) e)
ok("拒绝多条语句", inherits(err2, "error"))
err3 <- tryCatch(.db_clean_sql("  "), error = function(e) e)
ok("拒绝空 SQL", inherits(err3, "error"))

## ---- SQL 守卫：写操作变体（以 SELECT/WITH 开头也必须拦下）----
err4 <- tryCatch(.db_clean_sql("WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x"),
                 error = function(e) e)
ok("拒绝 WITH...INSERT（数据修改 CTE）", inherits(err4, "error"))
err5 <- tryCatch(.db_clean_sql("WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x"),
                 error = function(e) e)
ok("拒绝 WITH...DELETE（数据修改 CTE）", inherits(err5, "error"))
err6 <- tryCatch(.db_clean_sql("SELECT * INTO newtable FROM t"), error = function(e) e)
ok("拒绝 SELECT INTO", inherits(err6, "error"))
err7 <- tryCatch(.db_clean_sql("select setval('seq1', 100)"), error = function(e) e)
ok("拒绝 setval（序列写函数）", inherits(err7, "error"))
ok("字符串字面量含关键字不误伤",
   identical(.db_clean_sql("select * from t where note = 'please update the record'"),
             "select * from t where note = 'please update the record'"))
ok("转义引号字符串不误伤",
   identical(.db_clean_sql("select * from t where note = 'it''s an update log'"),
             "select * from t where note = 'it''s an update log'"))
ok("列名含关键字子串不误伤",
   identical(.db_clean_sql("select update_time, created_at from t where drop_reason is null"),
             "select update_time, created_at from t where drop_reason is null"))
ok("replace() 读函数不误伤",
   identical(.db_clean_sql("select replace(name, 'a', 'b') from t"),
             "select replace(name, 'a', 'b') from t"))

## ---- SQL 守卫：P2-4 方言转义 / 副作用函数 / 合法字符串 ----
bs <- "SELECT 'a\\'' INTO OUTFILE '/tmp/x' -- '"
ok("拒绝 MySQL 反斜杠转义绕过 INTO OUTFILE",
   inherits(tryCatch(.db_clean_sql(bs), error = function(e) e), "error"))
ok("MySQL 方言同样拒绝反斜杠转义绕过",
   inherits(tryCatch(.db_clean_sql(bs, "mysql"), error = function(e) e), "error"))
ok("拒绝 MySQL 可执行注释 /*! ... */ 中的 INTO OUTFILE",
   inherits(tryCatch(.db_clean_sql("SELECT 1 /*!50000 INTO OUTFILE '/tmp/x' */", "mysql"),
                     error = function(e) e), "error"))
ok("MySQL 反斜杠转义字符串不误伤",
   identical(.db_clean_sql("select 'it\\'s; fine' as note", "mysql"),
             "select 'it\\'s; fine' as note"))
ok("字符串内分号不误伤",
   identical(.db_clean_sql("select 'a;b' as x"), "select 'a;b' as x"))
ok("字符串内写关键字不误伤",
   identical(.db_clean_sql("select 'delete; update; drop' as note"),
             "select 'delete; update; drop' as note"))
dq <- "select $$a;b update drop$$ as note, $tag$another; setval(1)$tag$ as note2"
ok("PG dollar-quoted 字符串中的分号/关键字不误伤", identical(.db_clean_sql(dq), dq))
ok("PG 方言 dollar-quoted 字符串通过", identical(.db_clean_sql(dq, "postgres"), dq))
commented <- "select 1 -- drop update\n, 2 as b"
ok("注释里的关键字不误伤", identical(.db_clean_sql(commented), commented))

side_fx <- c(
  "SELECT pg_read_file('/etc/passwd')",
  "SELECT pg_ls_dir('.')",
  "SELECT pg_stat_file('x')",
  "SELECT pg_read_binary_file('x')",
  "SELECT lo_import('/etc/passwd')",
  "SELECT lo_export(1234, '/tmp/x')",
  "SELECT lo_create(0)",
  "SELECT lo_unlink(1234)",
  "SELECT * FROM dblink('dbname=x', 'select 1') AS t(a int)",
  "SELECT dblink_exec('dbname=x', 'delete from t')",
  "SELECT pg_terminate_backend(123)",
  "SELECT pg_cancel_backend(123)",
  "SELECT pg_reload_conf()",
  "SELECT set_config('a', 'b', false)",
  "SELECT nextval('seq1')",
  "SELECT load_file('/etc/passwd')",
  "SELECT pg_sleep(5)"
)
for (q in side_fx) {
  ok(paste0("拒绝副作用 SELECT 函数: ", sub("^SELECT ", "", q)),
     inherits(tryCatch(.db_clean_sql(q), error = function(e) e), "error"))
}
ok("字符串里的副作用函数名不误伤",
   identical(.db_clean_sql("select * from t where note = 'pg_read_file; nextval; drop'"),
             "select * from t where note = 'pg_read_file; nextval; drop'"))
ok("双引号引用的副作用函数名也被拒绝",
   inherits(tryCatch(.db_clean_sql('SELECT "pg_read_file"(\'/etc/passwd\')', "postgres"),
                     error = function(e) e), "error"))
ok("反引号引用的副作用函数名也被拒绝",
   inherits(tryCatch(.db_clean_sql("SELECT `load_file`('/etc/passwd')", "mysql"),
                     error = function(e) e), "error"))
ok("PG E-string 中的分号不误伤",
   identical(.db_clean_sql("SELECT E'it\\'s; ok' AS note", "postgres"),
             "SELECT E'it\\'s; ok' AS note"))
ok("双引号标识符里的关键字不误伤",
   identical(.db_clean_sql('select "update" from t'), 'select "update" from t'))
ok("反引号标识符里的关键字不误伤",
   identical(.db_clean_sql("select `delete` from t"), "select `delete` from t"))

## ---- SQL 守卫：复审补充（嵌套注释 / 标识符内 $tag$ / 引号函数名+注释 / 扩展副作用函数）----
pg_into_dollar <- "SELECT 1 AS a$x$ INTO newtable -- $x$"
ok("拒绝 PG 标识符内 $tag$ 误判造成的 INTO 绕过（postgres 方言）",
   inherits(tryCatch(.db_clean_sql(pg_into_dollar, "postgres"), error = function(e) e), "error"))
ok("拒绝 PG 标识符内 $tag$ 绕过（默认未知驱动同样不吞 INTO）",
   inherits(tryCatch(.db_clean_sql(pg_into_dollar), error = function(e) e), "error"))
ok("真正的 PG dollar-quoted 字符串（带分号/关键字/单引号）仍不误伤",
   identical(.db_clean_sql("SELECT $$it's; update ok$$ AS note", "postgres"),
             "SELECT $$it's; update ok$$ AS note"))

ok("拒绝 PG 引号函数名 + 块注释 + ( 的 pg_read_file 绕过",
   inherits(tryCatch(.db_clean_sql("SELECT \"pg_read_file\"/*x*/('/etc/passwd')", "postgres"),
                     error = function(e) e), "error"))
ok("拒绝 PG 引号函数名 + 行注释 + ( 的 pg_read_file 绕过",
   inherits(tryCatch(.db_clean_sql("SELECT \"pg_read_file\"--x\n('/etc/passwd')", "postgres"),
                     error = function(e) e), "error"))
ok("拒绝 PG schema 限定 + 引号函数名 + 注释绕过",
   inherits(tryCatch(.db_clean_sql("SELECT pg_catalog.\"pg_read_file\" /*x*/ ('/etc/passwd')", "postgres"),
                     error = function(e) e), "error"))
ok("拒绝 MySQL 反引号函数名 + 块注释 + ( 绕过",
   inherits(tryCatch(.db_clean_sql("SELECT `load_file`/**/('/etc/passwd')", "mysql"),
                     error = function(e) e), "error"))
ok("拒绝 MySQL 反引号函数名 + 行注释 + ( 绕过",
   inherits(tryCatch(.db_clean_sql("SELECT `load_file` -- x\n('/etc/passwd')", "mysql"),
                     error = function(e) e), "error"))

nested_pg_bypass <- "SELECT /* outer /* inner */ ' */ pg_read_file('/etc/passwd')"
ok("拒绝 PG 嵌套块注释内单引号吞掉后续真实 pg_read_file 调用的绕过",
   inherits(tryCatch(.db_clean_sql(nested_pg_bypass, "postgres"), error = function(e) e), "error"))
ok("PG 合法嵌套块注释（含 delete 等词）不误伤",
   identical(.db_clean_sql("SELECT 1 /* outer /* inner */ delete note */", "postgres"),
             "SELECT 1 /* outer /* inner */ delete note */"))
ok("未知方言遇到嵌套块注释保守拒绝而非按错误方言放行",
   inherits(tryCatch(.db_clean_sql("SELECT 1 /* outer /* inner */ delete */"), error = function(e) e), "error"))

more_pg_fx <- c(
  "SELECT lo_from_bytea(0, 'x')",
  "SELECT lo_put(1234, 0, 'x')",
  "SELECT query_to_xml('SELECT pg_read_file(''/etc/passwd'')', true, false, '')",
  "SELECT pg_rotate_logfile()",
  "SELECT pg_switch_wal()",
  "SELECT pg_export_snapshot()",
  "SELECT pg_create_restore_point('x')",
  "SELECT dblink_connect('host=evil dbname=postgres')",
  "SELECT pg_try_advisory_lock(1)",
  "SELECT pg_try_advisory_xact_lock_shared(1)",
  "SELECT pg_sleep_for('1 hour')",
  "SELECT pg_ls_waldir()",
  "SELECT pg_ls_logdir()",
  "SELECT pg_log_backend_memory_contexts(pg_backend_pid())",
  "SELECT pg_stat_reset()",
  "SELECT gin_clean_pending_list('idx'::regclass)",
  "SELECT pg_file_write('x', 'y', false)",
  "SELECT pg_logical_emit_message(true, 'p', 'm')")
for (q in more_pg_fx) {
  ok(paste0("拒绝补充 PG 副作用/动态执行函数: ", substr(q, 1, 58)),
     inherits(tryCatch(.db_clean_sql(q, "postgres"), error = function(e) e), "error"))
}
more_mysql_fx <- c(
  "SELECT SLEEP(30)",
  "SELECT BENCHMARK(10000000, MD5('x'))",
  "SELECT GET_LOCK('glyph', 30)",
  "SELECT RELEASE_ALL_LOCKS()",
  "SELECT sys_exec('id')",
  "SELECT sys_eval('id')")
for (q in more_mysql_fx) {
  ok(paste0("拒绝补充 MySQL 副作用函数: ", q),
     inherits(tryCatch(.db_clean_sql(q, "mysql"), error = function(e) e), "error"))
}
for (q in c("SELECT load_extension('/tmp/evil')", "SELECT writefile('/tmp/x', 'y')",
            "SELECT readfile('/etc/passwd')")) {
  ok(paste0("拒绝补充通用/ODBC 后端副作用函数: ", q),
     inherits(tryCatch(.db_clean_sql(q, "odbc"), error = function(e) e), "error"))
}
ok("普通读函数/列名不被新增黑名单误伤",
   identical(.db_clean_sql("SELECT sleep_hours, update_time, ls_dir_name FROM t WHERE note = 'sleep(30); get_lock'", "mysql"),
             "SELECT sleep_hours, update_time, ls_dir_name FROM t WHERE note = 'sleep(30); get_lock'"))

## ---- SQL 守卫：会话转义语义加固 / 按真实方言处理 ODBC ----
ok("MySQL sql_mode 过滤移除 NO_BACKSLASH_ESCAPES 与 ANSI_QUOTES，保留其余模式",
   identical(.db_filter_mysql_sql_mode("STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES,ANSI_QUOTES,NO_ENGINE_SUBSTITUTION"),
             "STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION") &&
     isTRUE(.db_mysql_mode_risky("STRICT_TRANS_TABLES,ANSI_QUOTES")) &&
     !isTRUE(.db_mysql_mode_risky("STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION")))
unsafe_mysql <- tryCatch(
  .db_clean_sql("SELECT 1", list(driver = "mysql", sqlDialect = "mysql",
                                 sqlEscapesSafe = FALSE, sqlEscapeDetail = "NO_BACKSLASH_ESCAPES")),
  error = function(e) e)
ok("无法确认/加固会话转义语义时保守拒绝自定义 SQL",
   inherits(unsafe_mysql, "error") && grepl("无法确认会话", conditionMessage(unsafe_mysql)))
odbc_mysql_ctx <- list(driver = "odbc", sqlDialect = "mysql", sqlEscapesSafe = TRUE)
odbc_pg_ctx <- list(driver = "odbc", sqlDialect = "postgres", sqlEscapesSafe = TRUE)
ok("ODBC 已识别为 MySQL：反引号保留字/井号注释不再被 PG 规则误杀",
   identical(.db_clean_sql("SELECT `update` FROM t", odbc_mysql_ctx), "SELECT `update` FROM t") &&
     identical(.db_clean_sql("SELECT 1 # do not update this", odbc_mysql_ctx),
               "SELECT 1 # do not update this"))
ok("ODBC 已识别为 PostgreSQL：dollar-quoted 字符串不再被 MySQL 规则误杀",
   identical(.db_clean_sql("SELECT $$it's ok$$ AS note", odbc_pg_ctx),
             "SELECT $$it's ok$$ AS note"))
ok("ODBC 方言仍未知时保守双规则（至少不因放宽而漏拦写操作）",
   inherits(tryCatch(.db_clean_sql("SELECT 1; DELETE FROM t", list(driver = "odbc", sqlDialect = "odbc")),
                     error = function(e) e), "error"))
ok("ODBC 方言探测映射",
   identical(.db_odbc_dialect("PostgreSQL", "psqlODBC"), "postgres") &&
     identical(.db_odbc_dialect("MySQL", "MySQL ODBC"), "mysql") &&
     identical(.db_odbc_dialect("MariaDB", ""), "mysql") &&
     identical(.db_odbc_dialect("SQLite", "SQLite3 ODBC"), "sqlite") &&
     identical(.db_odbc_dialect("Microsoft SQL Server", "ODBC Driver 17 for SQL Server"), "sqlserver"))

## ---- SQL 守卫（2026-12-21 复审）：PG U& Unicode 转义标识符 ----
ok("U& Unicode 转义纯解码：四位/六位/重复转义/代理对",
   identical(.db_pg_unicode_escape_decode(strsplit("pg_read\\005ffile", "")[[1]]), "pg_read_file") &&
     identical(.db_pg_unicode_escape_decode(strsplit("a!!b", "")[[1]], "!"), "a!b") &&
     identical(.db_pg_unicode_escape_decode(c("\\", "D", "8", "3", "D", "\\", "D", "E", "0", "0")), "\U0001F600") &&
     identical(.db_pg_unicode_escape_decode(strsplit("\\+000061b", "")[[1]]), "ab"))
ok("拒绝 U& 默认转义编码的 pg_read_file 调用",
   inherits(tryCatch(.db_clean_sql("SELECT U&\"pg_read\\005ffile\"('/etc/passwd')", "postgres"),
                     error = function(e) e), "error"))
ok("拒绝 U& 显式 UESCAPE '!' 编码的 pg_read_file 调用",
   inherits(tryCatch(.db_clean_sql("SELECT U&\"pg_read!005ffile\" UESCAPE '!'('/etc/passwd')", "postgres"),
                     error = function(e) e), "error"))
ok("拒绝 U& + UESCAPE 中间含空白/注释的调用",
   inherits(tryCatch(.db_clean_sql("SELECT U&\"pg_read!005ffile\" /*c*/ UESCAPE '!' /*d*/ ('/etc/passwd')", "postgres"),
                     error = function(e) e), "error"))
ok("拒绝 U& 六位 \\+XXXXXX 与大小写十六进制编码绕过",
   inherits(tryCatch(.db_clean_sql("SELECT U&\"pg_read\\+00005ffile\"('/etc/passwd')", "postgres"),
                     error = function(e) e), "error") &&
     inherits(tryCatch(.db_clean_sql("SELECT U&\"pg_read\\005Ffile\"('/etc/passwd')", "postgres"),
                       error = function(e) e), "error"))
ok("拒绝 U& 解码出的其他副作用函数（dblink_connect）",
   inherits(tryCatch(.db_clean_sql("SELECT U&\"dblink\\005fconnect\"('host=x')", "postgres"),
                     error = function(e) e), "error"))
ok("合法普通 U& 列标识符与 U& 字符串字面量不误伤",
   identical(.db_clean_sql("SELECT U&\"first\\0020name\" FROM t", "postgres"),
             "SELECT U&\"first\\0020name\" FROM t") &&
     identical(.db_clean_sql("SELECT U&\"pg_read_file\" FROM t", "postgres"),
               "SELECT U&\"pg_read_file\" FROM t") &&
     identical(.db_clean_sql("SELECT U&'d\\0061t\\+000061' AS s", "postgres"),
               "SELECT U&'d\\0061t\\+000061' AS s"))
ok("合法普通 U& 函数调用（非黑名单名）不误伤",
   identical(.db_clean_sql("SELECT U&\"my\\005ffunc\"('x')", "postgres"),
             "SELECT U&\"my\\005ffunc\"('x')") &&
     identical(.db_clean_sql("SELECT U&\"my!005ffunc\" UESCAPE '!'('x')", "postgres"),
               "SELECT U&\"my!005ffunc\" UESCAPE '!'('x')"))

## ---- SQL 守卫：关键字与副作用函数分开，普通同名列不误杀 ----
col_names_sql <- paste("SELECT sleep, benchmark, readfile, dblink_id, dblink_area,",
                       "pg_ls_count, release_lock, get_lock, writefile, eval, zipfile,",
                       "sys_set, pg_stat_force_next_flush, postgres_fdw_disconnect,",
                       "master_gtid_wait FROM logs")
for (drv in list("mysql", "postgres", NULL)) {
  ok(paste0("普通列名（sleep/readfile/benchmark/dblink_id/pg_ls_count/release_lock 等）不误杀: ",
            if (is.null(drv)) "generic" else drv),
     identical(.db_clean_sql(col_names_sql, drv), col_names_sql))
}
ok("列名例如 pg_read_file / dblink_connect 不带 '(' 时也按列名放行",
   identical(.db_clean_sql("SELECT pg_read_file, dblink_connect FROM t", "postgres"),
             "SELECT pg_read_file, dblink_connect FROM t"))
ok("同名函数带 '('（含注释/空白分隔）仍拒绝",
   all(vapply(c(
     list("SELECT sleep(1)", "mysql"),
     list("SELECT sleep/*!50000*/ (1)", "mysql"),
     list("SELECT sleep/*M!100100*/ /*x*/ (1)", "mysql"),
     list("SELECT readfile('/x')", "mysql"),
     list("SELECT pg_read_file /*x*/ ('/etc/passwd')", "postgres"),
     list("SELECT dblink_connect ('host=x')", "postgres"),
     list("SELECT \"pg_read_file\" /*x*/ ('/etc/passwd')", "postgres")),
     function(z) inherits(tryCatch(.db_clean_sql(z[[1]], z[[2]]), error = function(e) e), "error"),
     logical(1))))

## ---- SQL 守卫：补充遗漏的副作用函数 ----
more_pg_r3 <- c(
  "SELECT pg_stat_statements_reset()",
  "SELECT pg_stat_kcache_reset()",
  "SELECT pg_stat_force_next_flush()",
  "SELECT postgres_fdw_disconnect(12345)",
  "SELECT postgres_fdw_disconnect_all()")
for (q in more_pg_r3) {
  ok(paste0("拒绝补充 PG 副作用函数（2026-12-21）: ", sub("^SELECT ", "", q)),
     inherits(tryCatch(.db_clean_sql(q, "postgres"), error = function(e) e), "error"))
}
more_mysql_r3 <- c(
  "SELECT MASTER_GTID_WAIT('uuid:1', 1)",
  "SELECT SOURCE_GTID_WAIT('uuid:1', 1)",
  "SELECT sys_bineval('x')",
  "SELECT sys_set('a', 'b')")
for (q in more_mysql_r3) {
  ok(paste0("拒绝补充 MySQL 副作用函数（2026-12-21）: ", sub("^SELECT ", "", q)),
     inherits(tryCatch(.db_clean_sql(q, "mysql"), error = function(e) e), "error"))
}
for (q in c("SELECT eval('DELETE FROM t')", "SELECT zipfile('/tmp/x', 'a')",
            "SELECT zipfile_cds('/tmp/x')")) {
  ok(paste0("拒绝 SQLite eval/zipfile 动态/写文件函数: ", sub("^SELECT ", "", q)),
     inherits(tryCatch(.db_clean_sql(q, "odbc"), error = function(e) e), "error"))
}

## ---- SQL 守卫：MariaDB 复合 sql_mode 别名与连接状态字段 ----
risk_aliases <- c("ORACLE", "MSSQL", "DB2", "MAXDB", "POSTGRESQL", "ANSI", "ANSI_QUOTES", "NO_BACKSLASH_ESCAPES")
ok("MariaDB 复合 sql_mode 别名全部识别为风险模式",
   all(vapply(risk_aliases, function(a) isTRUE(.db_mysql_mode_risky(paste0("STRICT_TRANS_TABLES,", a))),
              logical(1))))
ok("过滤 sql_mode 会剥离 ORACLE/MSSQL/DB2/MAXDB/POSTGRESQL（防服务器重新展开 ANSI_QUOTES）",
   all(vapply(risk_aliases, function(a) {
     identical(.db_filter_mysql_sql_mode(paste0("STRICT_TRANS_TABLES,", a)), "STRICT_TRANS_TABLES")
   }, logical(1))) &&
     identical(.db_filter_mysql_sql_mode("strict_trans_tables,oracle,mssql,ansi_quotes"), "strict_trans_tables"))
ok("db_connections 状态透出 sqlDialect/sqlEscapesSafe/sqlEscapeDetail",
   {
     old <- DB_STATE$conns
     on.exit(DB_STATE$conns <- old, add = TRUE)
     DB_STATE$conns <- list("db-test" = list(
       id = "db-test", driver = "mysql", host = "h", dbname = "d", label = "x",
       opened = Sys.time(), sqlDialect = "mysql", sqlEscapesSafe = FALSE,
       sqlEscapeDetail = "sql_mode=ORACLE"))
     cc <- db_connections()
     length(cc) == 1 && identical(cc[[1]]$sqlDialect, "mysql") &&
       identical(cc[[1]]$sqlEscapesSafe, FALSE) &&
       identical(cc[[1]]$sqlEscapeDetail, "sql_mode=ORACLE")
   })

## ---- 标识符 ----
ok("Postgres 双引号", identical(.db_ident("postgres", "a"), '"a"'))
ok("MySQL 反引号", identical(.db_ident("mysql", "a"), "`a`"))
ok("转义双引号", identical(.db_ident("postgres", 'a"b'), '"a""b"'))
ok("表引用带 schema", identical(.db_table_ref("postgres", "public", "t"), '"public"."t"'))
ok("表引用无 schema", identical(.db_table_ref("postgres", "", "t"), '"t"'))

## ---- 驱动清单 ----
cat2 <- db_driver_catalog()
ok("三个远程驱动", length(cat2) == 3 &&
     all(c("postgres", "mysql", "odbc") %in% vapply(cat2, `[[`, "", "id")))
ok("驱动含 installed 字段", all(vapply(cat2, function(d) "installed" %in% names(d), TRUE)))

## ---- 错误脱敏 ----
ok("短密码不破坏错误信息",
   identical(.db_sanitize("port 5432 refused", list(password = "x")), "port 5432 refused"))
ok("长密码被掩码",
   !grepl("secretpass", .db_sanitize("secretpass bad", list(password = "secretpass"))))

## ---- 未知连接 ----
e1 <- tryCatch(db_preview("nope"), error = function(e) e)
ok("未知连接：预览报错", inherits(e1, "error") && grepl("连接", conditionMessage(e1)))
e2 <- tryCatch(db_import("nope"), error = function(e) e)
ok("未知连接：导入报错", inherits(e2, "error"))
ok("断开不存在的连接安全", isTRUE(db_disconnect("nope")))

cat(sprintf("\n===== 远程数据库测试: %d 通过 / %d 失败 =====\n", pass, fail))
quit(status = if (fail > 0) 1 else 0)
