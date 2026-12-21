# 复审回归（数据层 / 代码生成）：非语法列名、展示代码与引擎等价、填充类型安全、
# 0 行数据加行、导入临时文件清理、默认抽样种子、筛选摘要错误、DataStore 删除守卫。
# 运行: Rscript tests/test_review_data.R

if (.Platform$OS.type == "windows") {
  ok <- tryCatch(nzchar(Sys.setlocale("LC_CTYPE", ".UTF-8")), error = function(e) FALSE)
  if (!ok) try(Sys.setlocale("LC_CTYPE", "Chinese (Simplified)_China.utf8"), silent = TRUE)
}
options(warn = 1)
for (f in sort(list.files(file.path(getwd(), "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f, encoding = "UTF-8")
}
suppressPackageStartupMessages(library(ggplot2))

META <- meta_build_lookup(ggspec_build_meta())
tmp <- file.path(tempdir(), paste0("review-data-", as.integer(Sys.time()), "-", sample.int(1e6, 1)))
dir.create(tmp, showWarnings = FALSE, recursive = TRUE)
store_dir <- file.path(tmp, "store")
DataStore$bind(store_dir)
EditStore$bind(file.path(tmp, "edits.json"))
STATE <- list(data_store = DataStore, pin_store = Pins, edit_store = EditStore,
              raw_data = NULL, plot_dir = file.path(tmp, "plots"), meta = META)
dir.create(STATE$plot_dir, showWarnings = FALSE, recursive = TRUE)

pass <- 0L; fail <- 0L
ok <- function(label, cond) {
  if (isTRUE(cond)) { cat("[OK]", label, "\n"); pass <<- pass + 1L }
  else { cat("[FAIL]", label, "\n"); fail <<- fail + 1L }
}
same_df <- function(a, b) {
  if (!is.data.frame(a) || !is.data.frame(b)) return(FALSE)
  isTRUE(all.equal(a, b, check.attributes = FALSE)) &&
    identical(lapply(a, class), lapply(b, class)) &&
    identical(lapply(a, levels), lapply(b, levels))
}
raw_of <- function(src) {
  if (identical(src$type, "dataset")) return(dataset_load(src$name))
  if (identical(src$type, "user")) return(DataStore$get(src_id_of(src)))
  NULL
}
layer <- function(...) {
  base <- list(geom = "point", stat = "", position = list(type = "", params = list()),
               aes = list(x = list(map = "displ"), y = list(map = "hwy")),
               params = list(), aesParams = list())
  patch <- list(...)
  for (nm in names(patch)) base[[nm]] <- patch[[nm]]
  base
}
spec_of <- function(src, layers = list(layer()), prep = list()) {
  c(list(data = c(list(source = src), prep), layers = layers))
}
eval_code_df <- function(code, df = NULL) {
  env <- new.env(parent = globalenv())
  if (!is.null(df)) assign("df", df, envir = env)
  err <- tryCatch({ invisible(eval(parse(text = code), envir = env)); NULL },
                  error = function(e) e)
  if (inherits(err, "error")) return(list(error = conditionMessage(err), env = env))
  list(error = NULL, df = get("df", envir = env), env = env)
}
# 展示/导出完整代码执行后与渲染路径数据一致（含类型/因子水平）
check_display_parity <- function(label, spec) {
  gen <- tryCatch(ggspec_pipeline(spec, META, STATE), error = function(e) e)
  if (inherits(gen, "error")) {
    cat("[FAIL]", label, "生成失败:", conditionMessage(gen), "\n"); fail <<- fail + 1L; return(FALSE)
  }
  ev <- eval_code_df(gen$code)
  if (!is.null(ev$error)) {
    cat("[FAIL]", label, "展示代码执行失败:", ev$error, "\n", gen$code, "\n")
    fail <<- fail + 1L; return(FALSE)
  }
  d_engine <- tryCatch(ggspec_resolve_data(spec, STATE), error = function(e) e)
  if (inherits(d_engine, "error")) {
    cat("[FAIL]", label, "渲染路径数据失败:", conditionMessage(d_engine), "\n")
    fail <<- fail + 1L; return(FALSE)
  }
  # 未手工编辑时展示代码不写内部锚列 .gg_rid，比较前从引擎结果去掉
  edits <- STATE$edit_store$get(.keyof((spec$data %||% list())$source %||% list()))
  if (!length(edits)) {
    d_engine$.gg_rid <- NULL
    ev$df$.gg_rid <- NULL
  }
  if (!same_df(d_engine, ev$df)) {
    cat("[FAIL]", label, "展示代码数据与引擎不一致\n")
    print(all.equal(d_engine, ev$df, check.attributes = FALSE))
    cat(gen$code, "\n")
    fail <<- fail + 1L; return(FALSE)
  }
  cat("[OK]", label, "\n"); pass <<- pass + 1L
  invisible(TRUE)
}
# .prep_run(collect=TRUE) 的代码单独执行后与 data_prepare 一致
check_collect_parity <- function(label, df, prep) {
  d_engine <- tryCatch(data_prepare(df, prep), error = function(e) e)
  r <- tryCatch(.prep_run(df, prep, collect = TRUE, df_name = "df"), error = function(e) e)
  if (inherits(d_engine, "error") || inherits(r, "error")) {
    cat("[FAIL]", label, "引擎/摘要执行报错\n"); fail <<- fail + 1L; return(FALSE)
  }
  ev <- eval_code_df(r$code, df)
  if (!is.null(ev$error)) {
    cat("[FAIL]", label, "collect 代码执行失败:", ev$error, "\n", r$code, "\n")
    fail <<- fail + 1L; return(FALSE)
  }
  if (!same_df(d_engine, ev$df)) {
    cat("[FAIL]", label, "collect 代码与 data_prepare 不一致\n")
    print(all.equal(d_engine, ev$df, check.attributes = FALSE))
    cat(r$code, "\n"); fail <<- fail + 1L; return(FALSE)
  }
  cat("[OK]", label, "\n"); pass <<- pass + 1L
  invisible(TRUE)
}

cat("\n--- P1-1 非语法列名 ---\n")
ok("r_aes_value 仍返回裸映射列名", identical(r_aes_value(list(map = "blood pressure")), "blood pressure"))
al <- .aes_line(list(x = list(map = "blood pressure"), y = list(expr = "mpg + wt"),
                    colour = list(value = "red")))
ok("aes 只对列映射加反引号，表达式/常量保持原样",
   identical(al, "aes(x = `blood pressure`, y = mpg + wt, colour = \"red\")"))

# 真实导入向导 CSV：带空格表头必须能渲染，展示代码可执行
wiz_csv <- paste(c("blood pressure,outcome y,grp",
                   "120,1.5,A", "130,2.5,B", "140,3.5,A", "125,4.5,B",
                   "135,5.5,A", "145,6.5,B"), collapse = "\n")
wup <- import_upload("wizard.csv", "csv", jsonlite::base64_enc(charToRaw(wiz_csv)))
wpv <- import_preview(wup$token, list(delim = "comma", encoding = "UTF-8", header = TRUE))
ok("导入向导预览保留原始表头",
   identical(vapply(wpv$columns, `[[`, "", "name"), c("blood pressure", "outcome y", "grp")))
wcm <- import_commit_file(wup$token, list(delim = "comma", encoding = "UTF-8"), "向导数据")
wid <- wcm$id
spec_wiz <- list(
  data = list(source = list(type = "user", id = wid)),
  layers = list(layer(aes = list(x = list(map = "blood pressure"),
                                  y = list(map = "outcome y"),
                                  colour = list(map = "grp")))))
gen_wiz <- tryCatch(ggspec_pipeline(spec_wiz, META, STATE), error = function(e) e)
ok("向导非语法表头生成管线不报错", !inherits(gen_wiz, "error"))
if (!inherits(gen_wiz, "error")) {
  ok("生成 aes 使用反引号", grepl("aes(x = `blood pressure`, y = `outcome y`, colour = `grp`)",
                               gen_wiz$code, fixed = TRUE))
  ok("内联数据用安全 structure 构造且保留原始列名",
     grepl("structure(list(", gen_wiz$code, fixed = TRUE) &&
       grepl('names = c("blood pressure", "outcome y", "grp")',
             gen_wiz$code, fixed = TRUE))
  evw <- eval_code_df(gen_wiz$code)
  ok("向导展示代码可 eval 且列名不变",
     is.null(evw$error) && identical(names(evw$df), c("blood pressure", "outcome y", "grp")))
  pr <- tryCatch(ggspec_render_preview(spec_wiz, META, STATE, width = 320, height = 240, dpi = 72),
                 error = function(e) e)
  ok("真实向导 CSV 可渲染为图", !inherits(pr, "error") && isTRUE(pr$ok))
}

# 非语法列名贯穿 types/text/outlier/mutate/dropna/fillna/filter/dedup/sample
d_ns <- data.frame(
  `blood pressure` = c(100, 101, 102, 103, 104, 1000, NA, 105, 106, 107, 108, 109, 110, 111),
  `outcome y` = c(1, 2, NA, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14),
  `group label` = c(" A ", "b ", "a", " B", "a", "c", "b", "a", "B", "c", "a", "b", "b", "a"),
  `a-b` = c("1", "2", "3", "4", "5", "6", NA, "8", "9", "10", "11", "12", "13", "14"),
  `drop me` = c(NA, rep(1, 13)),
  check.names = FALSE, stringsAsFactors = FALSE)
id_ns <- DataStore$add(ggspec_with_rid(d_ns), "非语法加工")
prep_ns <- list(
  types = list(list(name = "a-b", type = "num")),
  text = list(list(name = "group label", op = "trim"), list(name = "group label", op = "upper")),
  outliers = list(list(name = "blood pressure", method = "iqr", k = 1.5, action = "winsor"),
                  list(name = "blood pressure", method = "iqr", k = 1.5, action = "flag"),
                  list(name = "a-b", method = "iqr", k = 1.5, action = "flag")),
  mutate = list(list(name = "ratio", expr = "`blood pressure` / `outcome y`"),
                list(name = "new col", expr = "`outcome y` * 2")),
  dropnaCols = list("drop me"), dropnaHow = "any",
  fillna = list(list(name = "a-b", method = "constant", value = "5"),
                list(name = "outcome y", method = "median")),
  filter = "`outcome y` >= 3 & `group label` != 'C'",
  dedupCols = list("group label"), dedupEnabled = TRUE,
  sample = 1, seed = NULL)
raw_ns <- DataStore$get(id_ns)
check_collect_parity("非语法列名 collect 代码 == 引擎", raw_ns, prep_ns)
spec_ns <- spec_of(list(type = "user", id = id_ns),
                   list(layer(aes = list(x = list(map = "new col"), y = list(map = "ratio"),
                                          colour = list(map = "group label")))),
                   prep_ns)
check_display_parity("非语法列名全步骤展示代码 == 引擎", spec_ns)
gns <- tryCatch(ggspec_pipeline(spec_ns, META, STATE), error = function(e) e)
if (!inherits(gns, "error")) {
  ok("各步骤列名均安全转义",
     all(vapply(c("df[[\"blood pressure\"]]", "df[[\"outcome y\"]]", "df[[\"group label\"]]",
                  "df[[\"a-b\"]]", "df[[\"new col\"]]", "df[[\"blood pressure_outlier\"]]",
                  "df[[\"a-b_outlier\"]]"),
                function(s) grepl(s, gns$code, fixed = TRUE), logical(1))))
  ok("空种子抽样展示代码写默认种子", grepl("set.seed(1L)", gns$code, fixed = TRUE))
}

# 内联数据保留非语法列名、因子水平、日期/整数类型
d_inline <- data.frame(
  `if` = 1:4,
  `a-b` = c(1.5, 2.5, 3.5, 4.5),
  `blood pressure` = c(120, 130, NA, 140),
  `outcome y` = factor(c("low", "high", "low", "high"), levels = c("low", "high")),
  `when day` = as.Date(c("2024-01-01", "2024-01-02", "2024-01-03", "2024-01-04")),
  check.names = FALSE, stringsAsFactors = FALSE)
id_inline <- DataStore$add(ggspec_with_rid(d_inline), "内联非语法")
spec_inline <- spec_of(list(type = "user", id = id_inline),
                       list(layer(aes = list(x = list(map = "if"), y = list(map = "a-b"),
                                              colour = list(map = "outcome y")))))
check_display_parity("内联用户数据非语法列名/类型保留", spec_inline)

cat("\n--- P1-1 / P1-2 手工编辑代码转义 ---\n")
ed_raw <- data.frame(`blood pressure` = c(10, 20, 30), `outcome y` = c(1, 2, 3),
                     `group label` = c("a", "b", "c"),
                     check.names = FALSE, stringsAsFactors = FALSE)
ed_id <- DataStore$add(ggspec_with_rid(ed_raw), "编辑非语法")
ed_key <- paste0("user:", ed_id)
EditStore$clear(ed_key)
for (op in list(
  list(kind = "cell", rid = 1, col = "blood pressure", value = 999),
  list(kind = "rowIns", values = list(`blood pressure` = 50, `outcome y` = 4, `group label` = "new")),
  list(kind = "colRen", from = "outcome y", to = "outcome value"),
  list(kind = "cell", rid = 2, col = "outcome value", value = 123),
  list(kind = "rowDel", rid = 3),
  list(kind = "colDel", col = "group label"))) EditStore$add(ed_key, op)
spec_ed <- spec_of(list(type = "user", id = ed_id),
                   list(layer(aes = list(x = list(map = "blood pressure"),
                                        y = list(map = "outcome value")))))
check_display_parity("非语法列名手工编辑展示代码 == 引擎", spec_ed)
ged <- tryCatch(ggspec_pipeline(spec_ed, META, STATE), error = function(e) e)
if (!inherits(ged, "error")) {
  ok("编辑代码对目标列/新增行列名安全转义",
     grepl("df[[\"blood pressure\"]]", ged$code, fixed = TRUE) &&
       grepl('names = c("blood pressure", "outcome y", "group label", ".gg_rid")',
             ged$code, fixed = TRUE) &&
       grepl("df[[\"group label\"]] <- NULL", ged$code, fixed = TRUE))
}
EditStore$clear(ed_key)

cat("\n--- P1-1/P1-2 文本替换/拆分代码 ---\n")
d_split <- data.frame(`raw text` = c("a-b", "c-d", "e"), check.names = FALSE)
prep_split <- list(text = list(
  list(name = "raw text", op = "replace", from = "a", to = "z"),
  list(name = "raw text", op = "split", sep = "-", into1 = "left part", into2 = "right part")))
check_collect_parity("非语法列名文本替换/拆分 collect == 引擎", d_split, prep_split)

cat("\n--- P1-2 编辑代码按列类型生成 ---\n")
d_edit_type <- data.frame(
  date = as.Date(c("2020-01-01", "2020-01-02")),
  fac = factor(c("a", "b"), levels = c("a", "b")),
  ord = ordered(c("lo", "hi"), levels = c("lo", "hi")),
  num = c(1, 2), lgl = c(TRUE, FALSE),
  stringsAsFactors = FALSE)
id_et <- DataStore$add(ggspec_with_rid(d_edit_type), "类型编辑")
ket <- paste0("user:", id_et)
EditStore$clear(ket)
for (op in list(
  list(kind = "cell", rid = 1, col = "date", value = "2024-02-03"),
  list(kind = "cell", rid = 2, col = "fac", value = "c"),
  list(kind = "cell", rid = 2, col = "ord", value = "new"),
  list(kind = "cell", rid = 1, col = "lgl", value = "false"),
  list(kind = "rowIns", values = list(date = "2024-02-04", fac = "d", ord = "new2",
                                      num = 3.5, lgl = TRUE)))) EditStore$add(ket, op)
spec_et <- spec_of(list(type = "user", id = id_et),
                   list(layer(aes = list(x = list(map = "date"), y = list(map = "num")))))
check_display_parity("Date/因子/逻辑编辑代码 == 引擎且保持类型", spec_et)
EditStore$clear(ket)

cat("\n--- P1-2 / P2-1 离群值代码与精度 ---\n")
d_out <- data.frame(x = c(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 100, NA))
for (method in c("iqr", "z")) {
  for (action in c("flag", "drop", "winsor")) {
    prep <- list(outliers = list(list(name = "x", method = method, k = 1.5, action = action)))
    check_collect_parity(sprintf("离群值 %s/%s collect 代码 == 引擎", method, action), d_out, prep)
    r <- .prep_run(d_out, prep, collect = TRUE)
    ev <- eval_code_df(r$code, d_out)
    if (!is.null(ev$error)) {
      ok(sprintf("离群值 %s/%s 展示代码可执行", method, action), FALSE)
    } else if (action == "flag") {
      ok(sprintf("离群值 %s/flag 标记正确", method),
         sum(ev$df$x_outlier) == 1L && isTRUE(ev$df$x_outlier[11]))
    } else if (action == "drop") {
      ok(sprintf("离群值 %s/drop 删除离群值而非保留", method),
         nrow(ev$df) == 11L && !100 %in% ev$df$x && all(is.na(ev$df$x[ev$df$.gg_rid == 12]) == FALSE))
    } else {
      ok(sprintf("离群值 %s/winsor 缩尾且保留 NA", method),
         max(ev$df$x, na.rm = TRUE) < 100 && sum(is.na(ev$df$x)) == 1L)
    }
    id_o <- DataStore$add(ggspec_with_rid(d_out), paste("离群", method, action))
    sp <- spec_of(list(type = "user", id = id_o),
                  list(layer(aes = list(x = list(map = "x"), y = list(map = "x")))),
                  prep)
    check_display_parity(sprintf("离群值 %s/%s 展示代码 == 引擎", method, action), sp)
  }
}
# 1e9 量级边界：6 位有效数字会把所有值误判为离群（P2-1）
bp_big <- data.frame(x = 1e9 + 1:100)
prep_big <- list(outliers = list(list(name = "x", method = "iqr", k = 1.5, action = "flag")))
r_big <- .prep_run(bp_big, prep_big, collect = TRUE)
ok("大数边界高精度不误标离群", sum(r_big$df$x_outlier) == 0L)
check_collect_parity("大数边界标志代码 == 引擎", bp_big, prep_big)
prep_big_drop <- list(outliers = list(list(name = "x", method = "iqr", k = 1.5, action = "drop")))
check_collect_parity("大数边界删除代码 == 引擎", bp_big, prep_big_drop)
ok("大数边界删除代码不误删行", nrow(data_prepare(bp_big, prep_big_drop)) == 100L)

cat("\n--- P1-2 数值填充/步骤顺序 ---\n")
spec_ozone <- spec_of(list(type = "dataset", name = "airquality"),
                      list(layer(aes = list(x = list(map = "Solar.R"), y = list(map = "Ozone")))),
                      list(fillna = list(list(name = "Ozone", method = "constant", value = "5"))))
check_display_parity("airquality Ozone 数值常量填充展示代码 == 引擎", spec_ozone)
do <- data_prepare(dataset_load("airquality"),
                   list(fillna = list(list(name = "Ozone", method = "constant", value = "5"))))
ok("数值常量填充保持 numeric 且无缺失", is.numeric(do$Ozone) && !anyNA(do$Ozone) && all(do$Ozone[is.na(dataset_load("airquality")$Ozone)] == 5))

# dropna 在 fillna 之前：先删含缺失行，再填另一列
d_order <- data.frame(x = c(1, NA, 3, 4), y = c(NA, 5, NA, 7))
prep_order <- list(dropnaCols = list("x"), dropnaHow = "any",
                   fillna = list(list(name = "y", method = "constant", value = "99")))
check_collect_parity("fillna+dropna 顺序 collect == 引擎", d_order, prep_order)
d_order_engine <- data_prepare(d_order, prep_order)
ok("先删后填结果行数正确", nrow(d_order_engine) == 3L && !anyNA(d_order_engine$y) &&
     all(d_order_engine$y == c(99, 99, 7)))
ro <- .prep_run(d_order, prep_order, collect = TRUE)
pos_drop <- grep("!apply(is.na(", ro$code, fixed = TRUE)
pos_fill <- grep("<- 99", ro$code, fixed = TRUE)
ok("展示代码顺序 dropna 在 fillna 之前", length(pos_drop) == 1L && length(pos_fill) == 1L && pos_drop < pos_fill)
id_ord <- DataStore$add(ggspec_with_rid(d_order), "顺序")
check_display_parity("fillna+dropna 顺序展示代码 == 引擎",
                     spec_of(list(type = "user", id = id_ord),
                             list(layer(aes = list(x = list(map = "x"), y = list(map = "y")))),
                             prep_order))

# 类型在文本之前：fct 后 upper 的列类型应与引擎一致（character）
d_txt <- data.frame(txt = factor(c(" A ", "b", NA)))
prep_txt <- list(types = list(list(name = "txt", type = "fct")),
                 text = list(list(name = "txt", op = "upper")))
check_collect_parity("type+text 顺序 collect == 引擎", d_txt, prep_txt)
dt_engine <- data_prepare(d_txt, prep_txt)
ok("fct 后 upper 结果列类型与引擎一致", is.character(dt_engine$txt) &&
     identical(dt_engine$txt, c(" A ", "B", NA_character_)))
rt <- .prep_run(d_txt, prep_txt, collect = TRUE)
ok("展示代码顺序 type 在 text 之前",
   grep("as.factor", rt$code, fixed = TRUE)[1] < grep("toupper", rt$code, fixed = TRUE)[1])
id_txt <- DataStore$add(ggspec_with_rid(d_txt), "文本顺序")
spec_txt <- spec_of(list(type = "user", id = id_txt),
                    list(layer(aes = list(x = list(map = "txt"), y = list(map = "txt")))),
                    prep_txt)
check_display_parity("type+text 顺序展示代码 == 引擎", spec_txt)

cat("\n--- P1-2(4) fillna 按列类型安全 ---\n")
fill_cases <- list(
  list(cls = "double", df = data.frame(x = c(1, NA, 3, 3)), value = "5",
       good = c(constant = TRUE, mean = TRUE, median = TRUE, mode = TRUE)),
  list(cls = "integer", df = data.frame(x = c(1L, NA, 3L, 3L)), value = "5",
       good = c(constant = TRUE, mean = TRUE, median = TRUE, mode = TRUE)),
  list(cls = "character", df = data.frame(x = c("a", NA, "b", "b")), value = "z",
       good = c(constant = TRUE, mean = FALSE, median = FALSE, mode = TRUE)),
  list(cls = "logical", df = data.frame(x = c(TRUE, NA, FALSE, TRUE)), value = "true",
       good = c(constant = TRUE, mean = FALSE, median = FALSE, mode = TRUE)),
  list(cls = "factor", df = data.frame(x = factor(c("a", NA, "b", "b"), levels = c("a", "b"))),
       value = "new", good = c(constant = TRUE, mean = FALSE, median = FALSE, mode = TRUE)),
  list(cls = "ordered", df = data.frame(x = ordered(c("a", NA, "b", "b"), levels = c("a", "b"))),
       value = "new", good = c(constant = TRUE, mean = FALSE, median = FALSE, mode = TRUE)),
  list(cls = "Date",
       df = data.frame(x = as.Date(c("2020-01-01", NA, "2020-01-03", "2020-01-03"))),
       value = "2024-02-03", good = c(constant = TRUE, mean = TRUE, median = TRUE, mode = TRUE)),
  list(cls = "POSIXct",
       df = data.frame(x = as.POSIXct(c("2020-01-01 00:00:00", NA,
                                        "2020-01-03 00:00:00", "2020-01-03 00:00:00"), tz = "UTC")),
       value = "2024-02-03 12:00:00", good = c(constant = TRUE, mean = TRUE, median = TRUE, mode = TRUE))
)
for (fc in fill_cases) {
  x_orig <- fc$df$x
  for (m in names(fc$good)) {
    label <- sprintf("fillna %s × %s", fc$cls, m)
    prep <- list(fillna = list(list(name = "x", method = m, value = fc$value)))
    if (isTRUE(fc$good[[m]])) {
      res <- tryCatch(data_prepare(fc$df, prep), error = function(e) e)
      if (inherits(res, "error")) {
        ok(paste(label, "应成功"), FALSE); next
      }
      x <- res$x
      typed_ok <- switch(fc$cls,
        double = is.double(x),
        integer = is.integer(x) || is.double(x),
        character = is.character(x),
        logical = is.logical(x),
        factor = is.factor(x) && !is.ordered(x),
        ordered = is.ordered(x),
        Date = inherits(x, "Date"),
        POSIXct = inherits(x, "POSIXct") && identical(attr(x, "tzone"), attr(x_orig, "tzone")))
      extra_ok <- switch(m,
        constant = {
          if (fc$cls %in% c("factor", "ordered"))
            identical(as.character(x[is.na(x_orig)]), fc$value) && fc$value %in% levels(x)
          else if (fc$cls == "Date") identical(x[is.na(x_orig)], as.Date(fc$value))
          else if (fc$cls == "POSIXct") identical(as.numeric(x[is.na(x_orig)]),
                                                   as.numeric(as.POSIXct(fc$value, tz = "UTC")))
          else if (fc$cls == "logical") isTRUE(x[is.na(x_orig)])
          else if (fc$cls == "character") identical(x[is.na(x_orig)], fc$value)
          else all(x[is.na(x_orig)] == as.numeric(fc$value))
        },
        mean = TRUE, median = TRUE,
        mode = {
          obs <- x_orig[!is.na(x_orig)]
          tab <- sort(table(obs), decreasing = TRUE)
          if (fc$cls %in% c("factor", "ordered")) {
            !anyNA(x) && identical(as.character(x[is.na(x_orig)]), names(tab)[1])
          } else if (fc$cls == "Date") identical(x[is.na(x_orig)], as.Date(names(tab)[1]))
          else if (fc$cls == "POSIXct") !anyNA(x) && identical(as.numeric(x[is.na(x_orig)]), as.numeric(obs[which.max(vapply(obs, function(v) sum(obs == v), 1))]))
          else if (fc$cls == "logical") isTRUE(x[is.na(x_orig)])
          else !anyNA(x)
        })
      ok(paste(label, "类型/值正确"), typed_ok && !anyNA(x) && extra_ok)
      r <- tryCatch(.prep_run(fc$df, prep, collect = TRUE, df_name = "df"), error = function(e) e)
      if (inherits(r, "error")) {
        ok(paste(label, "collect 不报错"), FALSE)
      } else {
        ev <- eval_code_df(r$code, fc$df)
        ok(paste(label, "展示代码 == 引擎"), is.null(ev$error) && same_df(res, ev$df))
      }
    } else {
      err <- tryCatch({ data_prepare(fc$df, prep); NULL }, error = function(e) e)
      ok(paste(label, "明确报错"), inherits(err, "error") &&
           grepl("填充", conditionMessage(err), fixed = TRUE))
      r <- tryCatch(.prep_run(fc$df, prep, collect = TRUE), error = function(e) e)
      ok(paste(label, "摘要记录错误步骤"), !inherits(r, "error") &&
           any(vapply(r$steps, function(s) identical(s$type, "fillna") && !is.null(s$error), logical(1))))
    }
  }
}

cat("\n--- P2-2 0 行数据加行保留类型/水平 ---\n")
d_empty <- data.frame(
  num = double(0), int = integer(0), chr = character(0), lgl = logical(0),
  fac = factor(character(0), levels = c("a", "b")),
  ord = ordered(character(0), levels = c("lo", "hi")),
  date = as.Date(character(0)),
  ts = as.POSIXct(character(0), tz = "UTC"),
  stringsAsFactors = FALSE)
d_empty <- ggspec_with_rid(d_empty)
ok(".template_of 空列保留类型与因子水平",
   is.double(.template_of(d_empty$num)) && is.integer(.template_of(d_empty$int)) &&
     inherits(.template_of(d_empty$date), "Date") &&
     identical(levels(.template_of(d_empty$fac)), c("a", "b")) &&
     inherits(.template_of(d_empty$ts), "POSIXct"))
d_added <- apply_data_edits(d_empty, list(list(kind = "rowIns", values = list(
  num = 2.5, int = 3L, chr = "x", lgl = TRUE, fac = "new", ord = "hi",
  date = "2024-01-02", ts = "2024-01-02 03:04:05"))))
ok("0 行加行后行数/锚正确", nrow(d_added) == 1L && identical(d_added$.gg_rid, 1L))
ok("0 行加行后各列类型保留",
   is.double(d_added$num) && is.integer(d_added$int) && is.character(d_added$chr) &&
     is.logical(d_added$lgl) && is.factor(d_added$fac) && !is.ordered(d_added$fac) &&
     is.ordered(d_added$ord) && inherits(d_added$date, "Date") &&
     inherits(d_added$ts, "POSIXct"))
ok("0 行加行后因子水平追加且顺序/属性正确",
   identical(levels(d_added$fac), c("a", "b", "new")) &&
     identical(as.character(d_added$fac), "new") &&
     identical(levels(d_added$ord), c("lo", "hi")) &&
     identical(as.character(d_added$ord), "hi"))
ok("0 行加行后值正确",
   d_added$num == 2.5 && d_added$int == 3L && d_added$chr == "x" && isTRUE(d_added$lgl) &&
     identical(format(d_added$date, "%Y-%m-%d"), "2024-01-02") &&
     identical(format(d_added$ts, "%Y-%m-%d %H:%M:%S", tz = "UTC"), "2024-01-02 03:04:05"))
d_added_na <- apply_data_edits(d_empty, list(list(kind = "rowIns", values = list())))
ok("0 行加行缺省值不变 character",
   is.double(d_added_na$num) && is.integer(d_added_na$int) && is.character(d_added_na$chr) &&
     is.logical(d_added_na$lgl) && is.factor(d_added_na$fac) && is.ordered(d_added_na$ord) &&
     inherits(d_added_na$date, "Date") && inherits(d_added_na$ts, "POSIXct") &&
     identical(as.character(d_added_na$chr), ""))

# 实际「先筛选成 0 行再添加一行」路径
d_iris0 <- data_prepare(dataset_load("iris"), list(filter = "Sepal.Length > 100"))
ok("筛选后 0 行", nrow(d_iris0) == 0L)
d_iris1 <- apply_data_edits(d_iris0, list(list(kind = "rowIns", values = list(
  Sepal.Length = 5, Sepal.Width = 3, Petal.Length = 2, Petal.Width = 0.5, Species = "新种"))))
ok("0 行 prepared iris 加行保留 numeric/因子新水平",
   nrow(d_iris1) == 1L && is.numeric(d_iris1$Sepal.Length) && is.numeric(d_iris1$Sepal.Width) &&
     is.factor(d_iris1$Species) && "新种" %in% levels(d_iris1$Species) &&
     identical(as.character(d_iris1$Species), "新种") &&
     all(c("setosa", "versicolor", "virginica") %in% levels(d_iris1$Species)))

cat("\n--- P2-6 导入临时文件清理 ---\n")
IMPORT_STATE$sessions <- list()
imp_csv <- function(tag) {
  txt <- paste(c("a,b", paste0(tag, ",2"), paste0(tag, "x,3")), collapse = "\n")
  import_upload(paste0(tag, ".csv"), "csv", jsonlite::base64_enc(charToRaw(txt)))
}
s1 <- imp_csv("one")
p1 <- IMPORT_STATE$sessions[[s1$token]]$path
ok("上传后临时文件存在", file.exists(p1))
pv1 <- import_preview(s1$token, list(delim = "comma", header = TRUE))
pv2 <- import_preview(s1$token, list(delim = "comma", header = TRUE))
ok("多步预览仍可用同一会话", identical(pv1$previewRows, pv2$previewRows) && file.exists(p1))
cm1 <- import_commit_file(s1$token, list(delim = "comma"), "清理测试")
ok("成功提交后删除临时文件并移除会话",
   !file.exists(p1) && is.null(IMPORT_STATE$sessions[[s1$token]]) && DataStore$info(cm1$id)$nrow == 2L)

s_old <- imp_csv("old")
old_path <- IMPORT_STATE$sessions[[s_old$token]]$path
IMPORT_STATE$sessions[[s_old$token]]$created <- Sys.time() - 5 * 3600
s_new <- imp_csv("new")
new_path <- IMPORT_STATE$sessions[[s_new$token]]$path
ok("prune 清理过期会话及其临时文件，保留新会话",
   !file.exists(old_path) && is.null(IMPORT_STATE$sessions[[s_old$token]]) &&
     file.exists(new_path) && !is.null(IMPORT_STATE$sessions[[s_new$token]]))
import_cancel(s_new$token)
ok("取消导入清理临时文件", !file.exists(new_path) && is.null(IMPORT_STATE$sessions[[s_new$token]]))
if (requireNamespace("RSQLite", quietly = TRUE)) {
  dbp <- file.path(tmp, paste0("imp-", as.integer(Sys.time()), ".sqlite"))
  con <- DBI::dbConnect(RSQLite::SQLite(), dbp)
  DBI::dbWriteTable(con, "t", data.frame(a = 1:3))
  DBI::dbDisconnect(con)
  ss <- import_upload("t.sqlite", "sqlite", jsonlite::base64_enc(readBin(dbp, "raw", file.info(dbp)$size)))
  sp <- IMPORT_STATE$sessions[[ss$token]]$path
  cs <- import_commit_sqlite(ss$token, "t", "清理sqlite")
  ok("SQLite 提交后临时文件也会清理",
     !file.exists(sp) && is.null(IMPORT_STATE$sessions[[ss$token]]) && cs$info$nrow == 3L)
  unlink(dbp)
} else {
  cat("[SKIP] RSQLite 未安装，跳过 SQLite 提交后临时文件清理用例\n")
}

cat("\n--- P2-7 空种子抽样可复现且与展示代码一致 ---\n")
raw_mpg <- dataset_load("mpg")
prep_seednull <- list(sample = 20, seed = NULL)
a1 <- data_prepare(raw_mpg, prep_seednull)
a2 <- data_prepare(raw_mpg, prep_seednull)
ok("空种子抽样渲染可复现", identical(a1$.gg_rid, a2$.gg_rid) && nrow(a1) == 20L)
check_collect_parity("空种子抽样 collect 代码 == 引擎", raw_mpg, prep_seednull)
id_seed <- DataStore$add(ggspec_with_rid(data.frame(x = as.numeric(1:25), y = as.numeric(1:25))), "seedtest")
spec_seed <- spec_of(list(type = "user", id = id_seed),
                     list(layer(aes = list(x = list(map = "x"), y = list(map = "y")))),
                     list(sample = 10, seed = NULL))
check_display_parity("空种子抽样展示代码 == 引擎", spec_seed)
gs <- ggspec_pipeline(spec_seed, META, STATE)
es <- eval_code_df(gs$code)
ds <- ggspec_resolve_data(spec_seed, STATE)
ok("空种子抽样默认 set.seed(1L) 行列一致",
   grepl("set.seed(1L)", gs$code, fixed = TRUE) && is.null(es$error) &&
     nrow(es$df) == 10L && isTRUE(all.equal(as.numeric(es$df$x), as.numeric(ds$x))) &&
     isTRUE(all.equal(as.numeric(es$df$y), as.numeric(ds$y))))

cat("\n--- P2-9 collect 模式非逻辑筛选报错 ---\n")
df_flt <- data.frame(a = 1:4)
strict_err <- tryCatch({ data_prepare(df_flt, list(filter = "a")); NULL }, error = function(e) conditionMessage(e))
summ <- data_prep_summary(df_flt, list(filter = "a"))
flt_step <- if (length(summ$steps)) summ$steps[[length(summ$steps)]] else NULL
ok("非逻辑筛选严格模式报错", !is.null(strict_err) && grepl("必须返回 TRUE/FALSE", strict_err, fixed = TRUE))
ok("collect 模式记录同样错误步骤而非静默成功",
   !is.null(flt_step) && identical(flt_step$type, "filter") &&
     !is.null(flt_step$error) && identical(flt_step$error, strict_err))

cat("\n--- P1-6 DataStore remove 守卫 ---\n")
victim_parent <- file.path(tmp, "victim.rds")
victim_dir <- file.path(store_dir, "victim.rds")
victim_id <- file.path(store_dir, "u9999.rds")
saveRDS(1:3, victim_parent); saveRDS(1:3, victim_dir); saveRDS(1:3, victim_id)
DataStore$remove("../victim")
DataStore$remove("../../victim")
DataStore$remove("victim")
DataStore$remove("u9999")
ok("remove 不删除路径穿越目标/不存在的 id",
   file.exists(victim_parent) && file.exists(victim_dir) && file.exists(victim_id))
id_valid <- DataStore$add(data.frame(a = 1:2), "可删")
vf <- file.path(store_dir, paste0(id_valid, ".rds"))
DataStore$remove(id_valid)
ok("remove 正常删除已存在 id", !file.exists(vf) && is.null(DataStore$info(id_valid)))
DataStore$remove(id_valid)
ok("重复 remove 不报错也不删别的文件", file.exists(victim_parent))
unlink(c(victim_parent, victim_dir, victim_id))

cat("\n--- 复审修复：分面非语法列名 ---\n")
d_fac <- data.frame(`blood pressure` = c(120, 130, 140, 150),
                    `outcome y` = c(1, 2, 3, 4), grp = c("A", "B", "A", "B"),
                    check.names = FALSE, stringsAsFactors = FALSE)
id_fac <- DataStore$add(ggspec_with_rid(d_fac), "分面非语法")
for (fc in list(list(label = "facet_wrap", facet = list(type = "wrap", vars = list("blood pressure"), params = list())),
                list(label = "facet_grid", facet = list(type = "grid", rows = list("grp"),
                                                        cols = list("outcome y"), params = list())))) {
  aes_f <- list(x = list(map = "blood pressure"), y = list(map = "outcome y"))
  sp_f <- list(data = list(source = list(type = "user", id = id_fac)),
               facet = fc$facet, layers = list(layer(aes = aes_f)))
  gen_f <- tryCatch(spec_to_code(sp_f, META, STATE), error = function(e) e)
  ok(paste(fc$label, "生成不报错"), !inherits(gen_f, "error"))
  if (!inherits(gen_f, "error")) {
    ok(paste(fc$label, "列名安全加反引号"),
       grepl("vars(`blood pressure`)", gen_f$code, fixed = TRUE) ||
         grepl("vars(`outcome y`)", gen_f$code, fixed = TRUE))
    ev_f <- eval_code_df(gen_f$eval_code, df = d_fac)
    ok(paste(fc$label, "生成代码可解析求值"), is.null(ev_f$error))
    rp_f <- tryCatch(ggspec_render_preview(sp_f, META, STATE, width = 240, height = 180, dpi = 72),
                     error = function(e) e)
    ok(paste(fc$label, "非语法列名可真实渲染"), !inherits(rp_f, "error") && isTRUE(rp_f$ok))
  }
}
ok("分面表达式保持原样",
   identical(.facet_call(list(type = "wrap", vars = list(list(expr = "factor(grp)")), params = list()), META),
             "facet_wrap(facets = vars(factor(grp)))"))
ok("分面纯字符串一律按列名反引号（含 . / ~grp）",
   identical(.facet_call(list(type = "grid", rows = list(".", "~grp"), cols = list("grp"), params = list()), META),
             "facet_grid(rows = vars(`.`, `~grp`), cols = vars(`grp`))"))

cat("\n--- 复审修复：collect/严格引擎受控求值环境（df / nrow(df)） ---\n")
d_env <- data.frame(x = 1:5, y = c(10, 20, 30, 40, 50))
id_env <- DataStore$add(ggspec_with_rid(d_env), "环境一致")
env_cases <- list(
  list(label = "filter 引用 df$x", prep = list(filter = "df$x > 2")),
  list(label = "mutate 引用 df$x", prep = list(mutate = list(list(name = "z", expr = "df$x * 2")))),
  list(label = "types 后 mutate 引用 df$x",
       prep = list(types = list(list(name = "x", type = "num")),
                   mutate = list(list(name = "z", expr = "df$x + 1")))),
  list(label = "outlier drop 后 nrow(df) 指向当前数据",
       prep = list(outliers = list(list(name = "x", method = "z", k = 0.1, action = "drop")),
                   mutate = list(list(name = "n", expr = "nrow(df)"))))
)
for (ec in env_cases) {
  sp_e <- list(data = c(list(source = list(type = "user", id = id_env)), ec$prep),
               layers = list(layer(aes = list(x = list(map = "x"), y = list(map = "y")))))
  actual_e <- tryCatch(ggspec_resolve_data(sp_e, STATE), error = function(e) e)
  gen_e <- tryCatch(spec_to_code(sp_e, META, STATE), error = function(e) e)
  ok(paste(ec$label, "：渲染数据不报错"), !inherits(actual_e, "error"))
  ok(paste(ec$label, "：生成无 prepErrors"),
     !inherits(gen_e, "error") && length(gen_e$prepErrors) == 0L)
  if (!inherits(actual_e, "error") && !inherits(gen_e, "error")) {
    actual_e$.gg_rid <- NULL
    ev_e <- eval_code_df(gen_e$code)
    ok(paste(ec$label, "：生成代码与渲染数据一致"),
       is.null(ev_e$error) && same_df(actual_e, ev_e$df))
  }
}
sm_env <- data_prep_summary(d_env, list(filter = "df$x > 2"))
ok("摘要引用 df$x 无错误且代码含筛选", length(sm_env$prepErrors) == 0L &&
     any(grepl("with(df, df$x > 2)", sm_env$code, fixed = TRUE)) &&
     any(grepl("df <- df[.gg_filter_val & !is.na(.gg_filter_val), , drop = FALSE]", sm_env$code, fixed = TRUE)))

cat("\n--- 复审修复：内联数据列名与 data.frame 形参冲突 ---\n")
for (bad in c("row.names", "check.names", "stringsAsFactors", "check.rows", "fix.empty.names")) {
  d_form <- data.frame(x = 1:4, stringsAsFactors = FALSE)
  d_form[[bad]] <- if (identical(bad, "row.names")) 11:14 else
    if (identical(bad, "stringsAsFactors")) c("a", "b", "c", "d") else c(TRUE, FALSE, TRUE, FALSE)
  d_form <- ggspec_with_rid(d_form)
  id_form <- DataStore$add(d_form, paste("内联形参", bad))
  sp_form <- spec_of(list(type = "user", id = id_form),
                     list(layer(aes = list(x = list(map = "x"), y = list(map = bad)))))
  gen_form <- tryCatch(spec_to_code(sp_form, META, STATE), error = function(e) e)
  ev_form <- if (inherits(gen_form, "error")) list(error = conditionMessage(gen_form)) else eval_code_df(gen_form$code)
  ok(paste("内联列", bad, "不冲突且值一致"),
     is.null(ev_form$error) && same_df(d_form[, c("x", bad)], ev_form$df))
}

cat("\n--- 复审修复：rowIns 形参冲突 / NULL 与缺失列 / 显式空串 ---\n")
d_ri <- data.frame(num = c(1.5, 2.5), flag = c(TRUE, FALSE), txt = c("u", "v"),
                   fac = factor(c("u", "v"), levels = c("u", "v")), stringsAsFactors = FALSE)
names(d_ri) <- c("row.names", "check.names", "txt", "fac")
id_ri <- DataStore$add(ggspec_with_rid(d_ri), "rowIns形参与空值")
key_ri <- paste0("user:", id_ri)
EditStore$clear(key_ri)
for (op in list(
  list(kind = "rowIns", values = list(`row.names` = 3.5, `check.names` = TRUE, fac = "new")),
  list(kind = "rowIns", values = list(`row.names` = 4.5, `check.names` = FALSE, txt = NULL, fac = "v")),
  list(kind = "rowIns", values = list(`row.names` = 5.5, `check.names` = TRUE, txt = "", fac = "new2"))))
  EditStore$add(key_ri, op)
sp_ri <- spec_of(list(type = "user", id = id_ri),
                 list(layer(aes = list(x = list(map = "txt"), y = list(map = "row.names")))))
act_ri <- tryCatch(ggspec_resolve_data(sp_ri, STATE), error = function(e) e)
gen_ri <- tryCatch(spec_to_code(sp_ri, META, STATE), error = function(e) e)
ok("rowIns 形参与空值：渲染路径成功", !inherits(act_ri, "error"))
ok("rowIns 形参与空值：生成无 prepErrors", !inherits(gen_ri, "error") && length(gen_ri$prepErrors) == 0L)
if (!inherits(act_ri, "error") && !inherits(gen_ri, "error")) {
  ev_ri <- eval_code_df(gen_ri$code)
  ok("rowIns 形参与空值：生成代码可执行", is.null(ev_ri$error))
  if (is.null(ev_ri$error)) {
    ok("rowIns 行数/内部锚/全部列保持", nrow(ev_ri$df) == 5L &&
         identical(ev_ri$df$.gg_rid, 1:5) &&
         identical(ev_ri$df$txt, c("u", "v", "", "", NA_character_)))
    ok("rowIns 因子新水平保持", is.factor(ev_ri$df$fac) &&
         identical(levels(ev_ri$df$fac), c("u", "v", "new", "new2")) &&
         identical(as.character(ev_ri$df$fac), c("u", "v", "new", "v", "new2")))
    ok("rowIns 形参冲突/NULL/缺失列/显式空串：same_df", same_df(act_ri, ev_ri$df))
    ok("rowIns 不再生成命名形参式 data.frame(...)", !grepl("data.frame(", gen_ri$code, fixed = TRUE) &&
         grepl("structure(list(", gen_ri$code, fixed = TRUE))
  }
}
EditStore$clear(key_ri)

cat("\n--- 复审修复：文本拆分目标列覆盖源列 ---\n")
d_sp <- data.frame(x = c("a-b", "c-d", "e"), z = 1:3, stringsAsFactors = FALSE)
prep_sp <- list(text = list(list(name = "x", op = "split", sep = "-", into1 = "x", into2 = "y")))
act_sp <- data_prepare(d_sp, prep_sp)
check_collect_parity("split into1==源列 collect == 引擎", d_sp, prep_sp)
ok("split into1==源列 y 取自原始源列", identical(act_sp$y, c("b", "d", NA_character_)))
d_same <- data.frame(x = c("a-b", "c-d", "e"), z = 1:3, stringsAsFactors = FALSE)
prep_same <- list(text = list(list(name = "x", op = "split", sep = "-", into1 = "x", into2 = "x")))
check_collect_parity("split into1==into2==源列 collect == 引擎", d_same, prep_same)

cat("\n--- 复审修复：collect 错误进入 spec_to_code prepErrors/warnings，无孤立 set.seed ---\n")
d_pe <- ggspec_with_rid(data.frame(x = 1:4, y = c(10, 20, 30, 40)))
id_pe <- DataStore$add(d_pe, "准备错误传播")
pe_cases <- list(
  list(label = "mutate 报错后仍筛选", prep = list(mutate = list(list(name = "z", expr = "does_not_exist(x)")), filter = "x > 1")),
  list(label = "非 logical 筛选 + 显式种子", prep = list(filter = "x", dedupEnabled = TRUE, dedupCols = list("x"), sample = 1, seed = 1)),
  list(label = "filter 求值报错 + 后续 mutate", prep = list(filter = "missing_col > 1", mutate = list(list(name = "z", expr = "x * 2")))),
  list(label = "错误筛选 + 默认种子", prep = list(sample = 2, seed = NULL, filter = "missing_col > 1"))
)
for (pc in pe_cases) {
  sp_pe <- list(data = c(list(source = list(type = "user", id = id_pe)), pc$prep), layers = list(layer()))
  gen_pe <- tryCatch(spec_to_code(sp_pe, META, STATE), error = function(e) e)
  ok(paste(pc$label, "：返回 prepErrors"),
     !inherits(gen_pe, "error") && is.character(gen_pe$prepErrors) && length(gen_pe$prepErrors) >= 1L)
  if (!inherits(gen_pe, "error")) {
    ok(paste(pc$label, "：warnings 同步包含 prepErrors"), identical(gen_pe$warnings, gen_pe$prepErrors))
    ok(paste(pc$label, "：无孤立 set.seed"),
       !any(grepl("^\\s*set\\.seed\\(", strsplit(gen_pe$code, "\n")[[1]])))
    sm_pe <- data_prep_summary(d_pe, pc$prep)
    ok(paste(pc$label, "：摘要 prepErrors 与 spec_to_code 一致"), identical(sm_pe$prepErrors, gen_pe$prepErrors))
  }
}
gen_ok <- spec_to_code(list(
  data = list(source = list(type = "user", id = id_pe), filter = "x > 1"),
  layers = list(layer())), META, STATE)
ok("正常准备 prepErrors 为空 character", is.character(gen_ok$prepErrors) && length(gen_ok$prepErrors) == 0L)
ok("spec_to_code 代码首行 library(ggplot2)",
   identical(strsplit(gen_ok$code, "\n", fixed = TRUE)[[1]][1], "library(ggplot2)"))

cat("\n--- 2026-12-21：df 隐藏 .gg_rid（ncol/length/names/df$.gg_rid）引擎 vs 内联 vs bundle ---\n")
d_hid <- data.frame(a = 1:3, b = c(4, 5, 6), stringsAsFactors = FALSE)
prep_hid <- list(mutate = list(
  list(name = "k", expr = "ncol(df)"),
  list(name = "ln", expr = "length(df)"),
  list(name = "nm", expr = "paste(names(df), collapse = '|')"),
  list(name = "no_rid", expr = "is.null(df$.gg_rid)")
))
id_hid <- DataStore$add(ggspec_with_rid(d_hid), "隐藏锚列语义")
sp_hid <- spec_of(list(type = "user", id = id_hid),
                  list(layer(aes = list(x = list(map = "a"), y = list(map = "b")))),
                  prep_hid)
act_hid <- ggspec_resolve_data(sp_hid, STATE)
ok("隐藏锚列：引擎表达式看不到 .gg_rid 且逐步骤列数正确",
   isTRUE(all(act_hid$k == 2)) && isTRUE(all(act_hid$ln == 3)) &&
     all(act_hid$nm == "a|b|k|ln") && all(isTRUE(act_hid$no_rid) | act_hid$no_rid))
act_hid_vis <- act_hid[, setdiff(names(act_hid), ".gg_rid"), drop = FALSE]
gen_hid <- spec_to_code(sp_hid, META, STATE)
ev_hid <- eval_code_df(gen_hid$code)
ok("隐藏锚列：内联生成代码与引擎一致（无编辑）",
   is.null(ev_hid$error) && length(gen_hid$prepErrors) == 0L && same_df(act_hid_vis, ev_hid$df))
hid_bdir <- file.path(tmp, "hid-bundle")
dir.create(hid_bdir, showWarnings = FALSE, recursive = TRUE)
saveRDS(d_hid, file.path(hid_bdir, "data.rds"))
old_hid <- getwd()
setwd(hid_bdir)
hid_lines <- .data_lines(sp_hid, STATE, df_name = "df", data_file = "data.rds")
ev_hid_b <- eval_code_df(paste(hid_lines, collapse = "\n"))
setwd(old_hid)
ok("隐藏锚列：bundle RDS 生成代码与引擎一致",
   is.null(ev_hid_b$error) && length(attr(hid_lines, "prepErrors") %||% character(0)) == 0L &&
     same_df(act_hid_vis, ev_hid_b$df))
# 带手工编辑时生成代码 prep 前有 .gg_rid 锚列，表达式也必须只看用户列
id_hid_ed <- DataStore$add(ggspec_with_rid(d_hid), "隐藏锚列+编辑")
key_hid <- paste0("user:", id_hid_ed)
EditStore$clear(key_hid)
EditStore$add(key_hid, list(kind = "cell", rid = 1, col = "a", value = 10))
sp_hid_ed <- spec_of(list(type = "user", id = id_hid_ed),
                     list(layer(aes = list(x = list(map = "a"), y = list(map = "b")))),
                     prep_hid)
act_he <- ggspec_resolve_data(sp_hid_ed, STATE)
gen_he <- spec_to_code(sp_hid_ed, META, STATE)
ev_he <- eval_code_df(gen_he$code)
ok("隐藏锚列：带编辑锚列时内联表达式仍只看到用户列且编辑生效",
   is.null(ev_he$error) && same_df(act_he, ev_he$df) &&
     all(ev_he$df$k == 2) && all(ev_he$df$ln == 3) && ev_he$df$a[1] == 10)

# bundle 侧（内联路径同样带编辑锚列 + 表达式只看用户列）
saveRDS(d_hid, file.path(hid_bdir, "data_ed.rds"))
old_hid <- getwd()
setwd(hid_bdir)
hid_lines_ed <- .data_lines(sp_hid_ed, STATE, df_name = "df", data_file = "data_ed.rds")
ev_hid_be <- eval_code_df(paste(hid_lines_ed, collapse = "\n"))
setwd(old_hid)
ok("隐藏锚列：bundle 带编辑时表达式与引擎一致",
   is.null(ev_hid_be$error) && same_df(act_he, ev_hid_be$df) &&
     all(ev_hid_be$df$k == 2) && all(ev_hid_be$df$ln == 3))
EditStore$clear(key_hid)

cat("\n--- 2026-12-21：零行 POSIXct tzone 内联保留 ---\n")
d_etz <- ggspec_with_rid(data.frame(
  ts = as.POSIXct(character(0), tz = "America/New_York"),
  stringsAsFactors = FALSE))
id_etz <- DataStore$add(d_etz, "零行时区")
sp_etz <- spec_of(list(type = "user", id = id_etz),
                  list(layer(aes = list(x = list(map = "ts"), y = list(map = "ts")))))
gen_etz <- spec_to_code(sp_etz, META, STATE)
ev_etz <- eval_code_df(gen_etz$code)
ok("零行 POSIXct 内联保留 tzone",
   is.null(ev_etz$error) && nrow(ev_etz$df) == 0L &&
     inherits(ev_etz$df$ts, "POSIXct") &&
     identical(attr(ev_etz$df$ts, "tzone"), "America/New_York") &&
     grepl('as.POSIXct(character(0), tz = "America/New_York")', gen_etz$code, fixed = TRUE))

cat("\n--- 2026-12-21：零用户列（只有 .gg_rid）但有行数 ---\n")
d_onlyrid <- ggspec_with_rid(data.frame(row.names = seq_len(3)))
id_onlyrid <- DataStore$add(d_onlyrid, "只有锚列")
key_or <- paste0("user:", id_onlyrid)
EditStore$clear(key_or)
EditStore$add(key_or, list(kind = "rowIns", values = list()))
sp_or <- list(data = list(source = list(type = "user", id = id_onlyrid),
                          mutate = list(list(name = "n", expr = "nrow(df)")),
                          filter = "nrow(df) >= 2"),
              layers = list(layer(aes = list(x = list(expr = "1"), y = list(expr = "1")))))
act_or <- tryCatch(ggspec_resolve_data(sp_or, STATE), error = function(e) e)
gen_or <- tryCatch(spec_to_code(sp_or, META, STATE), error = function(e) e)
ok("只有 .gg_rid：引擎保留行数/prep/rowIns 成功",
   !inherits(act_or, "error") && nrow(act_or) == 4L &&
     identical(as.integer(act_or$.gg_rid), 1:4) &&
     identical(as.numeric(act_or$n), c(3, 3, 3, NA_real_)))
if (!inherits(gen_or, "error")) {
  ev_or <- eval_code_df(gen_or$code)
  ok("只有 .gg_rid：内联代码保留行数/rid 且与引擎一致",
     is.null(ev_or$error) && same_df(act_or, ev_or$df) &&
       nrow(ev_or$df) == 4L && identical(as.integer(ev_or$df$.gg_rid), 1:4) &&
       grepl('names = ".gg_rid"', gen_or$code, fixed = TRUE))
} else {
  ok("只有 .gg_rid：内联代码保留行数/rid 且与引擎一致", FALSE)
}
EditStore$clear(key_or)

cat("\n--- 2026-12-21：parse_json_body 顶层数组标记 ---\n")
req_body <- function(txt) list(postBody = txt, .bodyData = NULL, rook.input = NULL)
b_empty <- parse_json_body(req_body(""))
b_blank <- parse_json_body(req_body(" \n\t "))
b_obj_empty <- parse_json_body(req_body("{}"))
b_obj <- parse_json_body(req_body('{"a": 1}'))
b_arr_empty <- parse_json_body(req_body("[]"))
b_arr_one <- parse_json_body(req_body("[1]"))
b_arr_obj <- parse_json_body(req_body(' [{"a": 1}] '))
ok("parse_json_body：空 body/空白/{} 返回普通 list 无属性",
   identical(b_empty, list()) && identical(b_blank, list()) &&
     is.list(b_obj_empty) && length(b_obj_empty) == 0L && is.null(attr(b_obj_empty, "json_array")) &&
     identical(b_obj$a, 1L) && is.null(attr(b_obj, "json_array")))
ok("parse_json_body：顶层数组 [] / [1] / [{...}] 标记 json_array=TRUE",
   is.list(b_arr_empty) && length(b_arr_empty) == 0L &&
     isTRUE(attr(b_arr_empty, "json_array")) &&
     identical(b_arr_one[[1]], 1L) && isTRUE(attr(b_arr_one, "json_array")) &&
     identical(b_arr_obj[[1]]$a, 1L) && isTRUE(attr(b_arr_obj, "json_array")))

cat(sprintf("\n===== 复审数据层回归: %d 通过 / %d 失败 =====\n", pass, fail))
unlink(tmp, recursive = TRUE)
quit(status = if (fail > 0) 1L else 0L)
