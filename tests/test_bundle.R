# 可复现包（P1-3）：图 + 数据 + 代码 + sessionInfo + 图注 + 项目文件
# 运行: Rscript tests/test_bundle.R （项目根目录）

if (.Platform$OS.type == "windows") {
  ok <- tryCatch(nzchar(Sys.setlocale("LC_CTYPE", ".UTF-8")), error = function(e) FALSE)
  if (!ok) try(Sys.setlocale("LC_CTYPE", "Chinese (Simplified)_China.utf8"), silent = TRUE)
}
options(warn = 1)
for (f in sort(list.files(file.path(getwd(), "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f, encoding = "UTF-8")
}
suppressPackageStartupMessages(library(ggplot2))

dir <- file.path(tempdir(), paste0("ggbundle-test-", as.integer(runif(1, 1, 1e9))))
DataStore$bind(dir)
EditStore$bind(file.path(dir, "edits.json"))
STATE <- list(data_store = DataStore, pin_store = Pins, edit_store = EditStore,
              raw_data = NULL, plot_dir = file.path(tempdir(), "ggbundle-out"),
              allowed_hosts = "127.0.0.1")
dir.create(STATE$plot_dir, showWarnings = FALSE, recursive = TRUE)
META <- meta_build_lookup(ggspec_build_meta())

pass <- 0; fail <- 0
ok <- function(label, cond) {
  if (isTRUE(cond)) { cat("[OK]", label, "\n"); pass <<- pass + 1 }
  else { cat("[FAIL]", label, "\n"); fail <<- fail + 1 }
}
same_df <- function(a, b) {
  if (!is.data.frame(a) || !is.data.frame(b)) return(FALSE)
  isTRUE(all.equal(a, b, check.attributes = FALSE)) &&
    identical(lapply(a, class), lapply(b, class)) &&
    identical(lapply(a, levels), lapply(b, levels))
}
# 真正独立 R 进程（不 attach ggplot2）：验证 --vanilla 下脚本自身可执行
rscript_bin <- file.path(R.home("bin"), if (.Platform$OS.type == "windows") "Rscript.exe" else "Rscript")
if (!file.exists(rscript_bin)) rscript_bin <- if (.Platform$OS.type == "windows") "Rscript.exe" else "Rscript"
run_vanilla <- function(dir, script = "figure.R", append = NULL) {
  old <- getwd()
  on.exit(setwd(old), add = TRUE)
  setwd(dir)
  if (!is.null(append)) {
    writeLines(c(readLines(script, warn = FALSE), append), "_check.R", useBytes = TRUE)
    script <- "_check.R"
  }
  out <- tryCatch(suppressWarnings(system2(rscript_bin, c("--vanilla", script),
                                           stdout = TRUE, stderr = TRUE)),
                  error = function(e) structure(conditionMessage(e), status = 1L))
  status <- attr(out, "status")
  if (is.null(status)) status <- 0L
  list(status = as.integer(status), output = paste(out, collapse = "\n"))
}

A <- function(...) {
  d <- list(...)
  lapply(d, function(v) list(map = as.character(v)))
}

mk <- function(src, layers) {
  list(data = list(source = src),
       layers = layers,
       scales = list(), theme = list(base = "prism", args = list(), elements = list()),
       labs = list(title = "测试图"), guides = list(), annotations = list())
}

# ---- 1. 上传数据：应带类型化 data.rds + data.csv，代码读 data.rds ----
d <- data.frame(group = c("A", "B", "A", "B"), value = c(1, 2, 3, 4))
id <- DataStore$add(d, "小数据")
spec <- mk(list(type = "user", id = id),
           list(list(geom = "col", aes = A(x = "group", y = "value"), params = list(), stat = "")))
res <- tryCatch(ggspec_bundle(spec, META, STATE, 900, 560, 300, "png"), error = function(e) e)
ok("用户数据：打包成功", !inherits(res, "error"))
if (!inherits(res, "error")) {
  files <- utils::unzip(res$path, list = TRUE)$Name
  ok("包含 figure.png", "figure.png" %in% files)
  ok("包含 figure.pdf", "figure.pdf" %in% files)
  ok("包含 data.csv", "data.csv" %in% files)
  ok("包含 data.rds", "data.rds" %in% files)
  ok("包含 figure.R", "figure.R" %in% files)
  ok("包含 sessionInfo/caption/README/project",
     all(c("sessionInfo.txt", "caption.md", "README.txt", "project.json") %in% files))
  exdir <- file.path(tempdir(), paste0("unz-", as.integer(runif(1, 1, 1e9))))
  utils::unzip(res$path, exdir = exdir)
  code <- paste(readLines(file.path(exdir, "figure.R"), warn = FALSE), collapse = "\n")
  ok("figure.R 首行 library(ggplot2)", identical(strsplit(code, "\n", fixed = TRUE)[[1]][1], "library(ggplot2)"))
  ok("代码从类型化 data.rds 读数据", grepl('df <- readRDS("data.rds")', code, fixed = TRUE))
  ok("代码不再从 data.csv 还原数据", !grepl('read.csv("data.csv",', code, fixed = TRUE))
  ok("代码含主题调用", grepl("theme_prism(", code, fixed = TRUE))
  cap <- paste(readLines(file.path(exdir, "caption.md"), warn = FALSE), collapse = "\n")
  ok("图注含数据来源", grepl("数据来源", cap, fixed = TRUE))
  ok("图注含尺寸", grepl("mm @ 300 dpi", cap, fixed = TRUE))
  pj <- jsonlite::fromJSON(file.path(exdir, "project.json"), simplifyVector = FALSE)
  ok("项目文件可解析", identical(pj$app, "ggplotgui") && !is.null(pj$spec))
  ok("项目文件内嵌数据", !is.null(pj$data$csv) && nzchar(pj$data$csv))
  van1 <- run_vanilla(exdir)
  ok("独立 Rscript --vanilla figure.R：普通用户 spec 包可执行",
     van1$status == 0L && !grepl("Error in |Execution halted", van1$output))
  unlink(exdir, recursive = TRUE)
}

# ---- 1b. 类型化 RDS：Date/POSIXct/factor/NA/高精度 + 类型化 fillna/rowIns ----
d_typed <- data.frame(
  date = as.Date(c("2024-01-01", NA, "2024-01-03", "2024-01-04")),
  ts = as.POSIXct(c("2024-01-01 10:00:00", NA, "2024-01-03 12:45:00", "2024-01-04 13:00:00"),
                  tz = "America/New_York"),
  fac = factor(c("b", NA, "b", "c"), levels = c("c", "b", "a")),
  chr = c("x", NA, "line\nbreak", "中文 \"q\""),
  num = c(1000000001.123456789, NA, 1000000003.987654321, -1e-21),
  stringsAsFactors = FALSE)
id_t <- DataStore$add(d_typed, "类型化数据")
key_t <- paste0("user:", id_t)
EditStore$clear(key_t)
EditStore$add(key_t, list(kind = "cell", rid = 1, col = "date", value = "2025-05-05"))
EditStore$add(key_t, list(kind = "rowIns", values = list(date = "2025-06-06", fac = "newlev", chr = NULL)))
prep_t <- list(fillna = list(list(name = "fac", method = "constant", value = "new"),
                              list(name = "date", method = "constant", value = "2024-02-01"),
                              list(name = "ts", method = "mean")),
               mutate = list(list(name = "ncol_df", expr = "ncol(df)"),
                             list(name = "len_df", expr = "length(df)"),
                             list(name = "names_df", expr = "paste(names(df), collapse = '|')"),
                             list(name = "no_rid", expr = "is.null(df$.gg_rid)")))
spec_t <- mk(list(type = "user", id = id_t),
             list(list(geom = "point", aes = A(x = "num", y = "date"), params = list(), stat = "")))
spec_t$data <- c(spec_t$data, prep_t)
res_t <- tryCatch(ggspec_bundle(spec_t, META, STATE, 800, 500, 150, "png"), error = function(e) e)
ok("类型化数据：打包成功", !inherits(res_t, "error"))
if (!inherits(res_t, "error")) {
  files_t <- utils::unzip(res_t$path, list = TRUE)$Name
  ok("类型化数据：包含 data.rds 与 data.csv", all(c("data.rds", "data.csv") %in% files_t))
  ex_t <- file.path(tempdir(), paste0("unz-typed-", as.integer(runif(1, 1, 1e9))))
  utils::unzip(res_t$path, exdir = ex_t)
  raw_t <- readRDS(file.path(ex_t, "data.rds"))
  ok("原始 RDS 保留列类型/水平/时区/NA/精度",
     identical(names(raw_t), names(d_typed)) &&
       inherits(raw_t$date, "Date") && inherits(raw_t$ts, "POSIXct") &&
       identical(attr(raw_t$ts, "tzone"), "America/New_York") &&
       is.factor(raw_t$fac) && identical(levels(raw_t$fac), c("c", "b", "a")) &&
       is.na(raw_t$chr[2]) && is.na(raw_t$ts[2]) && identical(raw_t$num, d_typed$num))
  code_t <- paste(readLines(file.path(ex_t, "figure.R"), warn = FALSE), collapse = "\n")
  ok("类型化 figure.R 首行 library(ggplot2)",
     identical(strsplit(code_t, "\n", fixed = TRUE)[[1]][1], "library(ggplot2)"))
  ok("类型化 figure.R 读取 data.rds", grepl('df <- readRDS("data.rds")', code_t, fixed = TRUE) &&
        !grepl("read.csv(", code_t, fixed = TRUE))
  van_t <- run_vanilla(ex_t, append = 'saveRDS(df, "reproduced.rds")')
  ok("类型化 figure.R 独立 Rscript --vanilla 可执行",
     van_t$status == 0L && !grepl("Error in |Execution halted", van_t$output))
  if (van_t$status == 0L) {
    rep_t <- readRDS(file.path(ex_t, "reproduced.rds"))
    act_t <- ggspec_resolve_data(spec_t, STATE)
    ok("类型化 figure.R 结果与画布数据一致（类型/值/水平/行锚）",
       same_df(act_t, rep_t) && identical(act_t$.gg_rid, rep_t$.gg_rid) &&
         identical(attr(act_t$ts, "tzone"), attr(rep_t$ts, "tzone")) &&
         identical(act_t$num, rep_t$num))
    ok("类型化 rowIns 新因子水平与 character NULL→空串一致",
       identical(levels(rep_t$fac), c("c", "b", "a", "new", "newlev")) &&
         identical(rep_t$chr[5], ""))
    ok("隐藏 .gg_rid：bundle 表达式只看到用户列（ncol/length/names/df$.gg_rid）",
       all(rep_t$ncol_df[1:4] == 5) && all(rep_t$len_df[1:4] == 6) &&
         all(rep_t$names_df[1:4] == "date|ts|fac|chr|num|ncol_df|len_df") &&
         all(rep_t$no_rid[1:4]) && is.na(rep_t$ncol_df[5]))
  }
  # 一键完整脚本（内联路径）：同一份类型化数据必须同样可执行且一致
  fs_t <- tryCatch(ggspec_full_script(spec_t, META, STATE), error = function(e) e)
  ok("类型化完整脚本生成成功", !inherits(fs_t, "error"))
  if (!inherits(fs_t, "error")) {
    txt_fs <- paste(fs_t, collapse = "\n")
    ok("类型化完整脚本首行 library(ggplot2)", identical(fs_t[1], "library(ggplot2)"))
    ok("类型化完整脚本走类型化内联而非 TODO/CSV",
       grepl("structure(list(", txt_fs, fixed = TRUE) &&
         !grepl("your_data.csv", txt_fs, fixed = TRUE) && !grepl("read.csv(", txt_fs, fixed = TRUE))
    writeLines(fs_t, file.path(ex_t, "full_script.R"), useBytes = TRUE)
    van_fs <- run_vanilla(ex_t, script = "full_script.R",
                          append = 'saveRDS(df, "reproduced-full.rds")')
    ok("类型化完整脚本独立 Rscript --vanilla 可执行",
       van_fs$status == 0L && !grepl("Error in |Execution halted", van_fs$output))
    if (van_fs$status == 0L) {
      rep_fs <- readRDS(file.path(ex_t, "reproduced-full.rds"))
      act_t2 <- ggspec_resolve_data(spec_t, STATE)
      ok("类型化完整脚本结果与画布数据一致",
         same_df(act_t2, rep_fs) && identical(act_t2$.gg_rid, rep_fs$.gg_rid) &&
           identical(act_t2$num, rep_fs$num))
      ok("隐藏 .gg_rid：内联完整脚本表达式只看到用户列（ncol/length/names/df$.gg_rid）",
         all(rep_fs$ncol_df[1:4] == 5) && all(rep_fs$len_df[1:4] == 6) &&
           all(rep_fs$names_df[1:4] == "date|ts|fac|chr|num|ncol_df|len_df") &&
           all(rep_fs$no_rid[1:4]) && is.na(rep_fs$ncol_df[5]))
    }
  }
  unlink(ex_t, recursive = TRUE)
}

# ---- 1c. 图库代码图快照打包：figure.R 与导出图都用 snapshot_df，不用当前 spec 数据 ----
snap_df <- ggspec_with_rid(data.frame(x = 1:5, y = c(10, 20, 15, 25, 30)))
code_snap <- paste("p <- ggplot2::ggplot(df, ggplot2::aes(x, y)) + ggplot2::geom_point()",
                   "p", sep = "\n")
spec_snap <- mk(list(type = "dataset", name = "mpg"), list())
res_snap <- tryCatch(ggspec_bundle(spec_snap, META, STATE, 480, 320, 96, "png",
                                   code = code_snap, snapshot_df = snap_df), error = function(e) e)
ok("快照代码图：bundle 成功（图导出也使用 snapshot_df）", !inherits(res_snap, "error"))
if (!inherits(res_snap, "error")) {
  files_s <- utils::unzip(res_snap$path, list = TRUE)$Name
  ok("快照代码图：包含 data.rds / figure.R", all(c("data.rds", "figure.R") %in% files_s))
  ex_s <- file.path(tempdir(), paste0("unz-snap-", as.integer(runif(1, 1, 1e9))))
  utils::unzip(res_snap$path, exdir = ex_s)
  ok("快照代码图：data.rds 与 snapshot_df 完全一致", identical(readRDS(file.path(ex_s, "data.rds")), snap_df))
  code_s <- paste(readLines(file.path(ex_s, "figure.R"), warn = FALSE), collapse = "\n")
  ok("快照代码图：figure.R 首行 library(ggplot2)",
     identical(strsplit(code_s, "\n", fixed = TRUE)[[1]][1], "library(ggplot2)"))
  ok("快照代码图：figure.R 直接读取快照且不引用当前 mpg",
     grepl('df <- readRDS("data.rds")', code_s, fixed = TRUE) &&
       !grepl("mpg", code_s, fixed = TRUE) && !grepl("subset(", code_s, fixed = TRUE))
  cap_s <- paste(readLines(file.path(ex_s, "caption.md"), warn = FALSE), collapse = "\n")
  ok("快照代码图：图注标明数据来自代码图保存的数据快照",
     grepl("数据来源：代码图保存的数据快照（5 行 × 2 列）", cap_s, fixed = TRUE))
  van_s <- run_vanilla(ex_s, append = 'saveRDS(df, "reproduced-snap.rds")')
  ok("快照代码图：独立 Rscript --vanilla figure.R 可执行且 df 与快照一致",
     van_s$status == 0L && !grepl("Error in |Execution halted", van_s$output) &&
       identical(readRDS(file.path(ex_s, "reproduced-snap.rds")), snap_df))

  # ggspec_full_script(snapshot_df=...)：单文件内联类型化快照，不复用当前 spec 数据/prep
  snap_typed <- ggspec_with_rid(data.frame(
    date = as.Date(c("2024-01-01", NA, "2024-01-03")),
    ts = as.POSIXct(c("2024-01-01 10:00:00", NA, "2024-01-03 12:45:00"), tz = "Asia/Shanghai"),
    fac = factor(c("b", NA, "c"), levels = c("c", "b", "a")),
    chr = c("x", NA, "line\nbreak 中文 \"q\""),
    num = c(1000000001.123456789, NA, -1e-21),
    stringsAsFactors = FALSE))
  code_snap_typed <- paste("p <- ggplot2::ggplot(df, ggplot2::aes(num, date)) + ggplot2::geom_point()",
                           "p", sep = "\n")
  fs_snap <- tryCatch(ggspec_full_script(spec_snap, META, STATE,
                                         code = code_snap_typed, snapshot_df = snap_typed),
                      error = function(e) e)
  ok("完整脚本 snapshot_df：生成成功", !inherits(fs_snap, "error"))
  if (!inherits(fs_snap, "error")) {
    txt_ss <- paste(fs_snap, collapse = "\n")
    ok("完整脚本 snapshot_df：首行 library(ggplot2) 且不自引用当前 mpg/prep",
       identical(fs_snap[1], "library(ggplot2)") &&
         !grepl("mpg", txt_ss, fixed = TRUE) &&
         !grepl("data.rds", txt_ss, fixed = TRUE) &&
         !grepl("fillna", txt_ss, fixed = TRUE))
    ok("完整脚本 snapshot_df：类型化内联 structure",
       grepl("df <- structure(list(", txt_ss, fixed = TRUE) &&
         grepl("as.POSIXct(\"2024-01-01 10:00:00.000000\", tz = \"Asia/Shanghai\")", txt_ss, fixed = TRUE) &&
         grepl('names = c("date", "ts", "fac", "chr", "num", ".gg_rid")', txt_ss, fixed = TRUE))
    writeLines(fs_snap, file.path(ex_s, "full_snap.R"), useBytes = TRUE)
    van_ss <- run_vanilla(ex_s, script = "full_snap.R",
                          append = 'saveRDS(df, "reproduced-full-snap.rds")')
    ok("完整脚本 snapshot_df：独立 Rscript --vanilla 可执行",
       van_ss$status == 0L && !grepl("Error in |Execution halted", van_ss$output))
    if (van_ss$status == 0L) {
      rep_ss <- readRDS(file.path(ex_s, "reproduced-full-snap.rds"))
      ok("完整脚本 snapshot_df：还原快照类型/值/水平/行锚/NA 一致",
         same_df(snap_typed, rep_ss) && identical(snap_typed$.gg_rid, rep_ss$.gg_rid) &&
           identical(attr(rep_ss$ts, "tzone"), "Asia/Shanghai") &&
           identical(rep_ss$num, snap_typed$num) &&
           identical(rep_ss$fac, snap_typed$fac))
    }
  }
  # 大快照单文件无法内联时明确报错
  big_snap <- data.frame(x = seq_len(5001))
  fs_big <- tryCatch(ggspec_full_script(spec_snap, META, STATE,
                                        code = "p <- ggplot2::ggplot(df, ggplot2::aes(x, x)) + ggplot2::geom_point()",
                                        snapshot_df = big_snap),
                     error = function(e) e)
  ok("完整脚本大 snapshot：明确报错而非静默用当前 spec 数据",
     inherits(fs_big, "error") && grepl("数据快照过大", conditionMessage(fs_big), fixed = TRUE))
  unlink(ex_s, recursive = TRUE)
}
# 代码图但 snapshot_df=NULL：保持旧逻辑（按 spec 数据源解析）
code_mpg <- paste("p <- ggplot2::ggplot(df, ggplot2::aes(displ, hwy)) + ggplot2::geom_point()",
                  "p", sep = "\n")
res_code_ds <- tryCatch(ggspec_bundle(spec_snap, META, STATE, 480, 320, 96, "png", code = code_mpg),
                        error = function(e) e)
ok("无 snapshot_df 的代码图 bundle：保持按 spec 数据源解析", !inherits(res_code_ds, "error"))
if (!inherits(res_code_ds, "error")) {
  ex_d <- file.path(tempdir(), paste0("unz-codeds-", as.integer(runif(1, 1, 1e9))))
  utils::unzip(res_code_ds$path, exdir = ex_d)
  code_d <- paste(readLines(file.path(ex_d, "figure.R"), warn = FALSE), collapse = "\n")
  ok("无 snapshot_df：figure.R 首行 library(ggplot2)",
     identical(strsplit(code_d, "\n", fixed = TRUE)[[1]][1], "library(ggplot2)"))
  ok("无 snapshot_df：figure.R 含 df <- mpg 且无 data.rds", grepl("df <- mpg", code_d, fixed = TRUE) &&
        !("data.rds" %in% utils::unzip(res_code_ds$path, list = TRUE)$Name))
  van_d <- run_vanilla(ex_d, append = 'saveRDS(df, "reproduced-code.rds")')
  ok("普通代码图包：独立 Rscript --vanilla figure.R 可执行",
     van_d$status == 0L && !grepl("Error in |Execution halted", van_d$output))
  if (van_d$status == 0L) {
    rep_d <- readRDS(file.path(ex_d, "reproduced-code.rds"))
    ok("普通代码图包：df 来自 mpg 数据源",
       is.data.frame(rep_d) && nrow(rep_d) == 234L && all(c("displ", "hwy") %in% names(rep_d)))
  }
  # 普通代码图（无 snapshot）完整脚本：首行 library 且 --vanilla 可执行
  fs_code <- tryCatch(ggspec_full_script(spec_snap, META, STATE, code = code_mpg),
                      error = function(e) e)
  ok("普通代码图完整脚本：首行 library(ggplot2) 且含 df <- mpg",
     !inherits(fs_code, "error") && identical(fs_code[1], "library(ggplot2)") &&
       grepl("df <- mpg", paste(fs_code, collapse = "\n"), fixed = TRUE))
  if (!inherits(fs_code, "error")) {
    writeLines(fs_code, file.path(ex_d, "full_code.R"), useBytes = TRUE)
    van_fc <- run_vanilla(ex_d, script = "full_code.R",
                          append = 'saveRDS(df, "reproduced-full-code.rds")')
    ok("普通代码图完整脚本：独立 Rscript --vanilla 可执行",
       van_fc$status == 0L && !grepl("Error in |Execution halted", van_fc$output) &&
         is.data.frame(readRDS(file.path(ex_d, "reproduced-full-code.rds"))) &&
         nrow(readRDS(file.path(ex_d, "reproduced-full-code.rds"))) == 234L)
  }
  unlink(ex_d, recursive = TRUE)
}

# ---- 1d. 准备步骤出错：bundle / 完整脚本不得把残缺代码当成功 ----
bad_spec <- mk(list(type = "dataset", name = "mpg"),
               list(list(geom = "point", aes = A(x = "displ", y = "hwy"), params = list(), stat = "")))
bad_spec$data$mutate <- list(list(name = "z", expr = "no_such_fn(displ)"))
res_bad <- tryCatch(ggspec_bundle(bad_spec, META, STATE, 480, 320, 96, "png"), error = function(e) e)
ok("准备出错：bundle 明确报错而非产出残缺 figure.R",
   inherits(res_bad, "error") && grepl("数据准备出错", conditionMessage(res_bad), fixed = TRUE))
fs_bad <- tryCatch(ggspec_full_script(bad_spec, META, STATE), error = function(e) e)
ok("准备出错：完整脚本明确报错",
   inherits(fs_bad, "error") && grepl("数据准备出错", conditionMessage(fs_bad), fixed = TRUE))

# ---- 2. 内置数据集：不需要 data.csv ----
spec2 <- mk(list(type = "dataset", name = "mpg"),
            list(list(geom = "point", aes = A(x = "displ", y = "hwy"), params = list(), stat = "")))
res2 <- tryCatch(ggspec_bundle(spec2, META, STATE, 800, 500, 300, "png"), error = function(e) e)
ok("数据集：打包成功", !inherits(res2, "error"))
if (!inherits(res2, "error")) {
  files2 <- utils::unzip(res2$path, list = TRUE)$Name
  ok("数据集：不含 data.csv", !"data.csv" %in% files2)
  ok("数据集：不含 data.rds", !"data.rds" %in% files2)
  ok("数据集：代码用 mpg", {
    ex <- file.path(tempdir(), paste0("unz2-", as.integer(runif(1, 1, 1e9))))
    utils::unzip(res2$path, exdir = ex)
    code <- paste(readLines(file.path(ex, "figure.R"), warn = FALSE), collapse = "\n")
    ok("数据集：figure.R 首行 library(ggplot2)",
       identical(strsplit(code, "\n", fixed = TRUE)[[1]][1], "library(ggplot2)"))
    van2 <- run_vanilla(ex)
    ok("数据集包：独立 Rscript --vanilla figure.R 可执行（mpg 随 ggplot2 可用）",
       van2$status == 0L && !grepl("Error in |Execution halted", van2$output))
    unlink(ex, recursive = TRUE)
    grepl("df <- mpg", code, fixed = TRUE)
  })
}

# ---- 3. 拼图模式应明确拒绝 ----
spec3 <- list(data = list(source = list(type = "none")), layers = list(),
              combine = list(active = TRUE, slots = list(list(pin = "P1", op = "+"))))
err <- tryCatch(ggspec_bundle(spec3, META, STATE, 800, 500, 300, "png"), error = function(e) e)
ok("拼图模式：给出明确错误", inherits(err, "error") && grepl("拼图", conditionMessage(err)))

cat(sprintf("\n===== 可复现包测试: %d 通过 / %d 失败 =====\n", pass, fail))
unlink(dir, recursive = TRUE)
quit(status = if (fail > 0) 1 else 0)
