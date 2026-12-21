#!/usr/bin/env Rscript
# Glyph 测试统一入口 —— 依次以子进程运行 tests/ 下的全部测试，汇总结果并给出退出码。
#
# 用法（在项目根目录）:
#   Rscript run_tests.R            # 全部测试
#   Rscript run_tests.R db         # 只跑文件名含 "db" 的测试（子串过滤）
#   Rscript run_tests.R --list     # 只列出要跑的文件，不运行
#
# 套件约定：只认 tests/test_*.R 与 tests/test_*.mjs。
# tests/ 下的 diag_*、e2e_*、review_findings.R 是一次性诊断脚本，不属于套件。

# ---- 定位仓库根（插件/IDE 可能以任意 CWD 启动）----
argsfile <- grep("^--file=", commandArgs(FALSE), value = TRUE)
scriptdir <- if (length(argsfile)) dirname(sub("^--file=", "", argsfile[1])) else getwd()
scriptdir <- normalizePath(scriptdir, winslash = "/", mustWork = FALSE)
setwd(scriptdir)

args <- commandArgs(trailingOnly = TRUE)
filter <- ""
if (length(args)) {
  nf <- args[!startsWith(args, "--")]
  if (length(nf)) filter <- nf[1]
}
list_only <- "--list" %in% args

r_tests <- sort(list.files("tests", pattern = "^test_.+\\.R$", full.names = TRUE))
mjs_tests <- sort(list.files("tests", pattern = "^test_.+\\.mjs$", full.names = TRUE))
if (nzchar(filter)) {
  r_tests <- grep(filter, r_tests, value = TRUE)
  mjs_tests <- grep(filter, mjs_tests, value = TRUE)
}

node_path <- Sys.which("node")
node_ok <- nzchar(node_path)

cat("Glyph 测试套件\n")
cat(sprintf("R: %s\nnode: %s\n",
            R.version.string,
            if (node_ok) "可用" else "未找到（.mjs 测试记为 SKIP）"))
cat(sprintf("待运行: %d 个 R 测试 + %d 个前端测试\n\n",
            length(r_tests), length(mjs_tests)))

if (list_only) {
  for (f in c(r_tests, mjs_tests)) cat(" ", f, "\n")
  quit(status = 0)
}

# results: list(file, status, secs, skip_count, skip_lines, unmarked_skip_lines)
#   status=0L 通过 / NA 表示整个文件被跳过；skip_count 统计输出里的 [SKIP] 标记，
#   有些测试缺少可选包时会打印 [SKIP] 但以 0 退出，不能静默混进“通过”。
#   unmarked_skip_lines 统计明显是“跳过报告”却没带 [SKIP] 标记的行：
#     只认去空白后以「跳过…」「缺少可选包…」「SKIP…」开头，或「…未安装：跳过…」的报告；
#     不认 ✓/✔/通过/ok/PASS/TAP ok 等通过行、FAIL/失败/not ok 等失败行、
#     含 R 赋值/调用（<-、cat(、print( 等）的代码行，以及普通解释句里的“跳过”二字。
#   这样旧式“静默跳过”仍会被 fail-on-skip 判失败，又不会误杀正常通过/测试标题/生成代码。
results <- list()
t_all <- Sys.time()

run_one <- function(cmd, f) {
  cat(sprintf("───── %s\n", f))
  t0 <- Sys.time()
  out <- suppressWarnings(tryCatch(
    system2(cmd, shQuote(f), stdout = TRUE, stderr = TRUE),
    error = function(e) structure(conditionMessage(e), status = 1L)
  ))
  status <- attr(out, "status")
  if (is.null(status) || !length(status)) status <- 0L
  if (length(out)) cat(paste0(out, collapse = "\n"), "\n", sep = "")
  skip_lines <- if (length(out)) out[grepl("\\[SKIP\\]", out, useBytes = TRUE)] else character(0)
  # 兼容尚未打标的历史写法：只匹配明显的跳过报告行，且该行没有 [SKIP] 标记
  unmarked_skip_lines <- if (length(out)) {
    raw <- out[grepl("跳过|缺少(可选包|依赖)|\\bSKIP\\b", out, ignore.case = TRUE) &
                 !grepl("\\[SKIP\\]", out, useBytes = TRUE)]
    trimmed <- trimws(raw)
    pass_or_fail <- grepl(
      "^(ok\\b|\\[OK\\]|PASS\\b|\\[PASS\\]|✓|✔|通过|失败|FAIL\\b|\\[FAIL\\]|FAILED\\b|not ok\\b|TAP\\s+ok|#\\s*(ok|pass)\\b)",
      trimmed, ignore.case = TRUE, perl = TRUE)
    code_line <- grepl("<-|->|\\b(cat|print|paste|sprintf)\\s*\\(|function\\s*\\(", trimmed, perl = TRUE)
    report_line <- grepl("^(跳过|缺少可选包|缺少依赖|缺可选包|\\[?SKIP\\]?(\\b|[:：\\s]|$))",
                         trimmed, ignore.case = TRUE, perl = TRUE) |
      grepl("未安装[：:]\\s*跳过", trimmed, perl = TRUE)
    raw[report_line & !pass_or_fail & !code_line]
  } else character(0)
  dt <- as.numeric(difftime(Sys.time(), t0, units = "secs"))
  status <- as.integer(status)
  if (is.na(status)) status <- 1L
  results[[length(results) + 1L]] <<- list(
    file = f, status = status, secs = dt,
    skip_count = length(skip_lines), skip_lines = skip_lines,
    unmarked_skip_lines = unmarked_skip_lines
  )
  cat(sprintf("  → %s (%.1fs)\n\n",
              if (identical(status, 0L)) "PASS" else sprintf("FAIL (exit %d)", status), dt))
}

rspec <- file.path(R.home("bin"), "Rscript")
for (f in r_tests) run_one(rspec, f)

for (f in mjs_tests) {
  if (node_ok) run_one(node_path, f) else {
    cat(sprintf("───── %s\n  → SKIP（未找到 node）\n\n", f))
    results[[length(results) + 1L]] <<- list(
      file = f, status = NA, secs = NA,
      skip_count = 1L, skip_lines = "未找到 node",
      unmarked_skip_lines = character(0)
    )
  }
}

## ---- 汇总 ----
npass <- sum(vapply(results, function(r) identical(r$status, 0L), TRUE))
nskip <- sum(vapply(results, function(r) is.na(r$status), TRUE))
nfail <- length(results) - npass - nskip
skip_counts <- vapply(results, function(r) {
  sc <- r$skip_count
  if (is.null(sc) || is.na(sc)) 0L else as.integer(sc)
}, integer(1))
nskip_markers <- sum(skip_counts)
unmarked_counts <- vapply(results, function(r) {
  u <- r$unmarked_skip_lines
  if (is.null(u) || !length(u)) 0L else length(u)
}, integer(1))
n_unmarked <- sum(unmarked_counts)
npass_marked <- sum(vapply(results, function(r) identical(r$status, 0L), TRUE) &
                      skip_counts > 0L)
elapsed <- as.numeric(difftime(Sys.time(), t_all, units = "secs"))

cat("════════════════════════════════════════\n")
if (nfail) for (r in results) if (!identical(r$status, 0L) && !is.na(r$status))
  cat(sprintf("  失败: %s\n", r$file))
if (nskip) for (r in results) if (is.na(r$status)) cat(sprintf("  跳过: %s\n", r$file))
if (nskip_markers > 0) {
  for (i in seq_along(results)) {
    if (skip_counts[[i]] > 0L) {
      cat(sprintf("  注意: %s 有 %d 处 [SKIP] 标记（退出码 %s）\n",
                  results[[i]]$file, skip_counts[[i]],
                  if (is.na(results[[i]]$status)) "NA" else as.character(results[[i]]$status)))
      shown <- head(results[[i]]$skip_lines, 5L)
      for (ln in shown) cat(sprintf("        %s\n", trimws(ln)))
    }
  }
}
if (npass_marked > 0L) {
  for (i in seq_along(results)) {
    if (identical(results[[i]]$status, 0L) && skip_counts[[i]] > 0L) {
      cat(sprintf("  说明: %s 退出码 0 但含 %d 处 [SKIP]（不计为完整通过）\n",
                  results[[i]]$file, skip_counts[[i]]))
    }
  }
}
if (n_unmarked > 0L) {
  cat(sprintf("警告: 检测到 %d 行疑似跳过输出缺少 [SKIP] 标记（测试需改用 cat(\"[SKIP] ...\")）：\n",
              n_unmarked))
  for (i in seq_along(results)) {
    if (unmarked_counts[[i]] > 0L) {
      cat(sprintf("  %s:\n", results[[i]]$file))
      for (ln in head(results[[i]]$unmarked_skip_lines, 5L))
        cat(sprintf("        %s\n", trimws(ln)))
    }
  }
}
if (n_unmarked > 0L) {
  cat(sprintf("总计: %d 通过%s / %d 失败 / %d 整体跳过；另有 %d 行未标记 [SKIP] 的疑似跳过输出，耗时 %.0fs\n",
              npass,
              if (npass_marked > 0L) sprintf("（其中 %d 个含跳过标记）", npass_marked) else "",
              nfail, nskip, n_unmarked, elapsed))
} else if (npass_marked > 0L) {
  cat(sprintf("总计: %d 通过（其中 %d 个含跳过标记） / %d 失败 / %d 跳过，耗时 %.0fs\n",
              npass, npass_marked, nfail, nskip, elapsed))
} else {
  cat(sprintf("总计: %d 通过 / %d 失败 / %d 跳过，耗时 %.0fs\n",
              npass, nfail, nskip, elapsed))
}
if (nskip_markers > 0) {
  cat(sprintf("警告: 共检测到 %d 处 [SKIP] 标记（缺可选包或运行环境依赖）\n",
              nskip_markers))
}
fail_on_skip <- tolower(trimws(Sys.getenv("GLYPH_TESTS_FAIL_ON_SKIP", ""))) %in%
  c("1", "true", "yes", "on")
has_any_skip <- nskip_markers > 0 || n_unmarked > 0
if (fail_on_skip && has_any_skip)
  cat("GLYPH_TESTS_FAIL_ON_SKIP 已启用：存在跳过用例或无 [SKIP] 标记的跳过输出，判为失败\n")
quit(status = if (nfail > 0 || (fail_on_skip && has_any_skip)) 1 else 0)
