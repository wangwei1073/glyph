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
