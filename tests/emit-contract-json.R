# 跨语言互通的手工诊断脚本（不属于 run_tests.R 套件：文件名不是 test_*.R）：
# 把三个 R/Node 工具产出的契约结果写成 JSON，方便交给 medstat 的报告层做人工核对。
#
# 运行（在仓库任意目录均可）：
#   Rscript tests/emit-contract-json.R [输出目录]
# 输出目录优先级：命令行位置参数 > 环境变量 GLYPH_CONTRACT_OUT > tempdir() 下的
#   glyph-contract-json。默认只写临时目录，不会在仓库外创建文件；只有显式指定
#   目录时才写到那里。

# ---- 锚定仓库根（允许从任意工作目录运行）----
invocation_dir <- getwd()
argsfile <- grep("^--file=", commandArgs(FALSE), value = TRUE)
if (length(argsfile)) {
  sd <- dirname(normalizePath(sub("^--file=", "", argsfile[1]), winslash = "/",
                             mustWork = FALSE))
  root <- if (identical(basename(sd), "tests")) dirname(sd) else sd
  if (file.exists(file.path(root, "R", "contract.R"))) setwd(root)
}

`%||%` <- function(a, b) if (is.null(a)) b else a
source("R/contract.R")

# ---- 输出目录（默认 tempdir；显式 arg/env 才写到别处）----
cli <- commandArgs(trailingOnly = TRUE)
cli <- cli[!startsWith(cli, "--")]
out_arg <- if (length(cli)) cli[[1]] else Sys.getenv("GLYPH_CONTRACT_OUT", unset = "")
if (!nzchar(trimws(out_arg))) {
  out_dir <- file.path(tempdir(), "glyph-contract-json")
} else {
  out_dir <- out_arg
  if (!grepl("^(?:[A-Za-z]:)?[/\\\\]", out_dir)) {
    out_dir <- file.path(invocation_dir, out_dir)
  }
}

out <- list()

# 1) Glyph：图为主，无统计表
out[["glyph"]] <- gg_contract_result(
  title = "年龄 vs 收缩压（按组别着色）",
  files = c("plot_1.png"),
  code = 'ggplot(df, aes(年龄, 收缩压, color = 组别)) + geom_point()',
  spec = list(geom = "point", x = "年龄", y = "收缩压", color = "组别"),
  snap = "snap-17f4bada", geoms = c("point")
)

# 空对象必须是具名空 list，否则 jsonlite 输出 []（数组），消费方会崩
EMPTY_OBJ <- structure(list(), names = character(0))

# 2) Meta：表为主，文献数据无快照
out[["meta"]] <- list(
  schema = "medsuite.result/1", tool = "meta", method = "meta_effect",
  title = "OR 合并效应（8 项研究）", n = 8L, snap = NULL, snap_hash = NULL,
  premise = list(), rows = list(),
  tables = list(list(
    caption = "表 1　OR 合并效应",
    columns = c("模型", "效应量", "95%CI", "显著性"),
    rows = list(c("随机效应", "1.42", "1.18 – 1.71", "P<0.001"))
  )),
  figures = list(), notes = list("共纳入 8 项研究。"), extras = EMPTY_OBJ
)

# 3) 预测模型：表 + 校准参数
out[["clinmodel"]] <- list(
  schema = "medsuite.result/1", tool = "clinmodel", method = "pred_logit",
  title = "Logistic 预测模型（AUC 0.752）", n = NULL, snap = NULL,
  snap_hash = "abc123def456", premise = list(), rows = list(),
  tables = list(
    list(caption = "表 1　模型摘要", columns = c("指标", "值"),
         rows = list(c("AUC（表观）", "0.781"), c("Brier", "0.152"))),
    list(caption = "表 2　模型系数", columns = c("变量", "OR", "95%CI", "显著性"),
         rows = list(c("年龄", "1.032", "1.014 – 1.050", "P<0.001")))
  ),
  figures = list(), notes = list("纳入 3 个变量。"), extras = EMPTY_OBJ
)

# ---- 先校验全部，再落盘；任何 FATAL 直接非零退出 ----
all_probs <- lapply(out, function(x) gg_contract_validate(x, strict = TRUE))
bad <- Filter(function(p) length(p) > 0L, all_probs)
if (length(bad)) {
  msg <- unlist(lapply(names(bad), function(nm) {
    paste0(nm, ": ", paste(bad[[nm]], collapse = "；"))
  }), use.names = FALSE)
  stop("契约校验失败：\n", paste(msg, collapse = "\n"))
}

dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)
if (!dir.exists(out_dir)) stop("无法创建输出目录：", out_dir)

for (nm in names(out)) {
  p <- file.path(out_dir, paste0(nm, ".json"))
  js <- jsonlite::toJSON(out[[nm]], auto_unbox = TRUE, null = "null", na = "null",
                         digits = NA)
  writeLines(enc2utf8(as.character(js)), p, useBytes = TRUE)
  cat("写出", normalizePath(p, winslash = "/", mustWork = FALSE), "\n")
}
