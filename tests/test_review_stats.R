# ggplotGUI - 2026-12-18 统计审查修复回归测试
# 运行: Rscript tests/test_review_stats.R
if (.Platform$OS.type == "windows") {
  ok <- tryCatch(nzchar(Sys.setlocale("LC_CTYPE", ".UTF-8")), error = function(e) FALSE)
  if (!ok) invisible(try(Sys.setlocale("LC_CTYPE", "Chinese (Simplified)_China.utf8"), silent = TRUE))
}
options(warn = 1)
for (f in sort(list.files(file.path(getwd(), "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f, encoding = "UTF-8")
}
suppressPackageStartupMessages(library(ggplot2))

pass <- 0L; fail <- 0L
chk <- function(label, cond) {
  if (isTRUE(cond)) { cat(sprintf("[OK] %s\n", label)); pass <<- pass + 1L }
  else { cat(sprintf("[FAIL] %s\n", label)); fail <<- fail + 1L }
}
near <- function(a, b, tol = 1e-6) {
  if (!length(a) || !length(b)) return(FALSE)
  if (length(a) != length(b)) return(FALSE)
  isTRUE(all(abs(as.numeric(a) - as.numeric(b)) <= tol))
}
run_env <- function(code, data, dir = NULL) {
  old <- if (!is.null(dir)) setwd(dir) else NULL
  if (!is.null(dir)) on.exit(setwd(old), add = TRUE)
  env <- new.env(parent = globalenv())
  assign("df", data, envir = env)
  val <- tryCatch(eval(parse(text = code), envir = env), error = function(e) e)
  list(env = env, value = val,
       error = if (inherits(val, "error")) val else NULL)
}
run_code <- function(code, data) {
  run_env(code, data)$value
}
run_code_tmp <- function(code, data) {
  res <- run_env(code, data, dir = tempdir())
  if (inherits(res$error, "error")) res$error else res$env
}
expand_tab <- function(mat, rn, cn) {
  data.frame(
    a = rep(rep(rn, times = ncol(mat)), times = as.vector(mat)),
    b = rep(rep(cn, each = nrow(mat)), times = as.vector(mat)),
    stringsAsFactors = FALSE)
}

# ============================================================
# P1-3 配对 t 检验：完整对、效应量、样本量、代码、配对长表
# ============================================================
pre <- 1:6
post <- pre + c(.10, .15, .16, .12, .09, .11)
d_pair <- data.frame(y = c(pre, post), g = factor(rep(c("前", "后"), each = 6)))

# 无缺失：同一组样本的配对检验
r0 <- .ggspec_stats_test(d_pair, y = "y", group = "g", method = "t.test.paired")
ref0 <- stats::t.test(post, pre, paired = TRUE)
chk("配对(无缺失)：p 与配对 t 一致", near(r0$p, ref0$p.value, 1e-8))
chk("配对(无缺失)：t 与配对 t 一致（后-前）", near(r0$statistic, as.numeric(ref0$statistic), 1e-6) &&
      r0$statistic > 0 && r0$estimate > 0)
chk("配对(无缺失)：df = k-1", near(r0$df, 5, 1e-8))
chk("配对(无缺失)：n = 2k", identical(r0$n, 12L))
chk("配对(无缺失)：效应量为 d_z = mean(diff)/sd(diff)",
    identical(r0$estimateName, "Cohen's d_z") &&
      near(r0$estimate, mean(post - pre) / stats::sd(post - pre), 1e-6))
chk("配对(无缺失)：每水平 n=k 标签",
    identical(r0$groups, list("前 (n=6)", "后 (n=6)")))
chk("配对(无缺失)：不做 Bartlett 检验",
    !any(grepl("Bartlett", unlist(r0$notes), fixed = TRUE)))
ev0 <- run_code(r0$code, d_pair)
chk("配对(无缺失)：代码可执行且 paired=TRUE",
    !inherits(ev0, "error") && grepl("paired = TRUE", r0$code, fixed = TRUE))
chk("配对(无缺失)：代码复现 p", !inherits(ev0, "error") && near(ev0$p.value, r0$p, 1e-10))

# post 第 3 对缺失：整对删除，不左移后续配对
d_pair_na <- d_pair
d_pair_na$y[6 + 3] <- NA_real_
r <- .ggspec_stats_test(d_pair_na, y = "y", group = "g", method = "t.test.paired")
ref <- stats::t.test(post[-3], pre[-3], paired = TRUE)
diff_ok <- post[-3] - pre[-3]
chk("配对(有 NA)：p 与完整对配对 t 一致", near(r$p, ref$p.value, 1e-8))
chk("配对(有 NA)：p≈0.0003783", near(r$p, 0.0003783, 1e-5) || near(r$p, 0.0003783, 1e-6))
chk("配对(有 NA)：t 与完整对配对 t 一致", near(r$statistic, as.numeric(ref$statistic), 1e-6))
chk("配对(有 NA)：df = 4", near(r$df, 4, 1e-8))
chk("配对(有 NA)：n = 2*k = 10（不是 11）", identical(r$n, 10L))
chk("配对(有 NA)：d_z = mean(diff)/sd(diff)",
    near(r$estimate, mean(diff_ok) / stats::sd(diff_ok), 1e-6))
chk("配对(有 NA)：每水平 n=5 标签",
    identical(r$groups, list("前 (n=5)", "后 (n=5)")))
chk("配对(有 NA)：extra 记录 k 与整对删除数",
    identical(r$extra$k, 5L) && identical(r$extra$n_incomplete, 1L))
chk("配对(有 NA)：notes 说明整对删除", any(grepl("整对删除", unlist(r$notes))))

ev <- run_code(r$code, d_pair_na)
chk("配对(有 NA)：生成代码可执行", !inherits(ev, "error"))
chk("配对(有 NA)：生成代码 reproduces p",
    !inherits(ev, "error") && near(ev$p.value, r$p, 1e-10))
chk("配对(有 NA)：代码用 paired=TRUE 且不在过滤前配对",
    grepl("paired = TRUE", r$code, fixed = TRUE) &&
      grepl("ok <- !is.na(pair1) & !is.na(pair2)", r$code, fixed = TRUE))

pd <- stats_paired_df(d_pair_na, "y", "g")
chk("配对长表：与检验使用相同完整对（k=5）", identical(pd$n, 5L) && nrow(pd$df) == 10)
chk("配对长表：id 为 1..5 重复两水平", identical(pd$df$id, c(1:5, 1:5)))
chk("配对长表：前水平值等于 pre[-3]",
    near(pd$df$value[pd$df$variable == "前"], pre[-3], 1e-12))
chk("配对长表：后水平值等于 post[-3]",
    near(pd$df$value[pd$df$variable == "后"], post[-3], 1e-12))

# 两水平都在不同位置有缺失：按原行序成对后整对删除
d_pos <- data.frame(
  y = c(1, NA, 3, 4, 2, 3, NA, 8),
  g = factor(rep(c("A", "B"), each = 4))
)
rp <- .ggspec_stats_test(d_pos, y = "y", group = "g", method = "t.test.paired")
refp <- stats::t.test(c(1, 4), c(2, 8), paired = TRUE)
chk("配对(各自不同位置缺失)：只保留第 1、4 对", near(rp$p, refp$p.value, 1e-8))
chk("配对(各自不同位置缺失)：k=2，n=4", identical(rp$n, 4L))
pdp <- stats_paired_df(d_pos, "y", "g")
chk("配对长表(不同位置缺失)：值保持列内原行序",
    identical(pdp$n, 2L) &&
      near(pdp$df$value[pdp$df$variable == "A"], c(1, 4), 1e-12) &&
      near(pdp$df$value[pdp$df$variable == "B"], c(2, 8), 1e-12))

# 分组缺失行不参与配对
d_gna <- rbind(d_pair_na, data.frame(y = c(999, 999), g = factor(c(NA, NA), levels = levels(d_pair$g))))
rgna <- .ggspec_stats_test(d_gna, y = "y", group = "g", method = "t.test.paired")
chk("配对(分组含 NA 行)：与忽略这些行一致", near(rgna$p, r$p, 1e-10) && identical(rgna$n, r$n))
chk("配对(分组含 NA 行)：代码排除 NA 分组", grepl("!is.na(pair_g)", rgna$code, fixed = TRUE))
evg <- run_code(rgna$code, d_gna)
chk("配对(分组含 NA 行)：代码复现 p",
    !inherits(evg, "error") && near(evg$p.value, rgna$p, 1e-10))
chk("配对长表(分组含 NA 行)：忽略分组缺失", identical(stats_paired_df(d_gna, "y", "g")$n, 5L))

# 组大小不等：明确报错，不截断
d_uneq <- data.frame(y = c(1, 2, 3, 10, 11, 12, 13),
                     g = factor(c(rep("A", 3), rep("B", 4))))
e_uneq <- tryCatch(.ggspec_stats_test(d_uneq, y = "y", group = "g",
                                      method = "t.test.paired"), error = function(e) e)
chk("配对(组大小不等)：检验明确报错不截断",
    inherits(e_uneq, "error") && grepl("一致|无法逐位置配对", conditionMessage(e_uneq)))
e_uneq_df <- tryCatch(stats_paired_df(d_uneq, "y", "g"), error = function(e) e)
chk("配对(组大小不等)：长表同样明确报错",
    inherits(e_uneq_df, "error") && grepl("一致|无法逐位置配对", conditionMessage(e_uneq_df)))

# ============================================================
# P1-4 逻辑回归因子结局/自定义水平因子自变量：保留水平顺序，app 与代码一致
# ============================================================
set.seed(20261218)
n_lr <- 90
x_lr <- rnorm(n_lr)
grp_lr <- factor(rep(c("中", "高", "低"), length.out = n_lr), levels = c("中", "高", "低"))
eta_lr <- -0.2 + 1.1 * x_lr + c(中 = 0, 高 = 0.7, 低 = -0.6)[as.character(grp_lr)]
y_lr <- factor(ifelse(runif(n_lr) < plogis(eta_lr), "Yes", "No"), levels = c("Yes", "No"))
d_lr <- data.frame(y = y_lr, x = x_lr, grp = grp_lr)
rl <- .ggspec_reg_fit(d_lr, y = "y", xs = c("x", "grp"), method = "logistic")
ref_lr <- stats::glm(y ~ x + grp, data = d_lr, family = stats::binomial())
chk("逻辑回归因子结局：保留水平顺序 Yes, No",
    identical(unlist(rl$outcomeLevels), c("Yes", "No")) && identical(rl$eventLevel, "No"))
chk("逻辑回归因子结局：参照水平为 Yes", identical(rl$referenceLevel, "Yes"))
chk("逻辑回归自定义因子自变量：保留水平顺序",
    identical(unlist(rl$factorLevels$grp), c("中", "高", "低")))
chk("逻辑回归因子结局：系数/OR 与直接 glm 一致（未反转）",
    near(rl$coefs$estimate, stats::coef(ref_lr), 1e-4) &&
      near(rl$coefs$expEstimate, exp(stats::coef(ref_lr)), 1e-3))
chk("逻辑回归因子结局：生成代码显式写出结局 levels",
    grepl('factor(df$y, levels = c("Yes", "No"))', rl$code, fixed = TRUE))
chk("逻辑回归因子自变量：生成代码显式写出因子 levels",
    grepl('factor(df$grp, levels = c("中", "高", "低"))', rl$code, fixed = TRUE))
chk("逻辑回归：notes 明示事件水平", any(grepl("结局事件", unlist(rl$notes))))
ev_lr <- run_env(rl$code, d_lr)
chk("逻辑回归因子结局：生成代码可执行", !inherits(ev_lr$error, "error"))
if (!inherits(ev_lr$error, "error")) {
  fit_lr <- get("fit", ev_lr$env)
  chk("逻辑回归因子结局：代码系数与直接 glm 一致",
      near(stats::coef(fit_lr), stats::coef(ref_lr), 1e-4))
  chk("逻辑回归因子结局：代码 OR 与后端一致",
      near(exp(stats::coef(fit_lr)), as.numeric(rl$coefs$expEstimate), 1e-3))
}

# 字符型自变量按字母序，但 app 与代码仍显式一致
d_lr$z <- rep(c("b", "a"), length.out = n_lr)
rz <- .ggspec_reg_fit(d_lr, y = "y", xs = c("x", "z"), method = "logistic")
ref_z <- stats::glm(y ~ x + z, data = d_lr, family = stats::binomial())
chk("逻辑回归字符自变量：字母序水平", identical(unlist(rz$factorLevels$z), c("a", "b")))
chk("逻辑回归字符自变量：与直接 glm 一致", near(rz$coefs$estimate, stats::coef(ref_z), 1e-4))
chk("逻辑回归字符自变量：代码显式 levels",
    grepl('factor(df$z, levels = c("a", "b"))', rz$code, fixed = TRUE))
ev_rz <- run_env(rz$code, d_lr)
chk("逻辑回归字符自变量：代码可执行并复现 OR",
    !inherits(ev_rz$error, "error") &&
      near(exp(stats::coef(get("fit", ev_rz$env))), exp(stats::coef(ref_z)), 1e-4))

# 线性回归的自定义因子水平同样保留
rlm <- .ggspec_reg_fit(data.frame(y = x_lr, grp = grp_lr), y = "y", xs = "grp", method = "lm")
reflm <- stats::lm(y ~ grp, data = data.frame(y = x_lr, grp = grp_lr))
chk("线性回归自定义因子水平：系数与直接 lm 一致",
    near(rlm$coefs$estimate, stats::coef(reflm), 1e-4))
ev_lm <- run_env(rlm$code, data.frame(y = x_lr, grp = grp_lr))
chk("线性回归自定义因子水平：代码系数一致",
    !inherits(ev_lm$error, "error") &&
      near(stats::coef(get("fit", ev_lm$env)), stats::coef(reflm), 1e-4))

# ============================================================
# P1-5 Table 1：数值评分仍是连续变量（mean(SD) / 连续 p）
# ============================================================
scoreA <- rep(c(1, 1, 2, 2, 3), each = 6)
scoreB <- rep(c(3, 4, 5, 4, 5), each = 6)
d_score <- data.frame(score = c(scoreA, scoreB),
                      arm = factor(rep(c("A", "B"), each = 30)))
rs <- .ggspec_table1(d_score, vars = "score", by = "arm", statId = "mean_sd", addP = TRUE)
chk("Table1 评分：生成成功", isTRUE(rs$ok))
cells_s <- unlist(rs$table)
chk("Table1 评分(1–5)：按均值(SD)而非 n(%) 汇总",
    any(grepl("1\\.80 \\(0\\.76\\)", cells_s)) &&
      any(grepl("4\\.20 \\(0\\.76\\)", cells_s)))
chk("Table1 评分(1–5)：未显示分类计数行", !any(grepl("^1 \\d+ \\(\\d+%\\)$", trimws(cells_s))))
p_cols <- grep("p", names(rs$table), ignore.case = TRUE, value = TRUE)
row_s <- rs$table[trimws(as.character(rs$table[[1]])) == "score", , drop = FALSE]
chk("Table1 评分：p 值为连续检验（显著）",
    nrow(row_s) >= 1 && length(p_cols) >= 1 &&
      grepl("<0\\.001|0\\.000", as.character(row_s[[p_cols[1]]][1])))
if (.ggspec_has_pkg("gtsummary")) {
  chk("Table1 评分：gtsummary 路径使用显式 continuous 类型",
      identical(rs$engine, "gtsummary") && grepl("type = stats::setNames", rs$code, fixed = TRUE))
  ev_t <- run_env(rs$code, d_score, dir = tempdir())
  chk("Table1 评分：生成代码可执行", !inherits(ev_t$error, "error"))
  if (!inherits(ev_t$error, "error") && exists("tbl", envir = ev_t$env, inherits = FALSE)) {
    df_t <- as.data.frame(get("tbl", envir = ev_t$env))
    chk("Table1 评分：生成代码也按均值(SD)汇总",
        any(grepl("1\\.80 \\(0\\.76\\)", unlist(df_t))))
  }
} else {
  cat("[SKIP] Table1 gtsummary 回归：未安装 gtsummary\n")
}
# 强制 base 引擎路径也按连续变量汇总
st_m <- .ggspec_t1_stat_by_id("mean_sd")
rb_score <- .ggspec_table1_base(d_score, vars = "score", by = "arm", st = st_m,
                                addP = TRUE, includeOverall = FALSE, digits = 2L, note = "")
cells_sb <- unlist(rb_score$table)
chk("Table1 base 评分(1–5)：均值(SD)",
    any(grepl("1\\.80 \\(0\\.76\\)", cells_sb)) &&
      any(grepl("4\\.20 \\(0\\.76\\)", cells_sb)))
chk("Table1 base 评分：p 为 t 检验（<0.001）",
    grepl("<0\\.001|0\\.000", rb_score$table[["p 值"]][rb_score$table[["特征"]] == "score"]))

# 9 个不同整数值：gtsummary 默认规则会误判为分类，显式 type 后仍是连续变量
d_score9 <- data.frame(score = rep(1:9, each = 10),
                       arm = factor(rep(c("A", "B"), each = 45)))
r9t <- .ggspec_table1(d_score9, vars = "score", by = "arm", statId = "mean_sd",
                      addP = FALSE, includeOverall = TRUE)
chk("Table1 评分(1–9)：按连续均值(SD)汇总（总体 5.00 (2.60)）",
    any(grepl("5\\.00 \\(2\\.60\\)", unlist(r9t$table))))

# ============================================================
# P2-14 Table 1 分组缺失：合计列与 n 只分析非缺失 by 的行；无分组不受影响
# ============================================================
d_miss <- data.frame(
  score = c(10, 12, 12, 10, 100, 100),
  arm = factor(c("A", "A", "B", "B", NA, NA), levels = c("A", "B"))
)
rmiss <- .ggspec_table1(d_miss, vars = "score", by = "arm", statId = "mean_sd",
                        addP = TRUE, includeOverall = TRUE)
chk("Table1 分组缺失：n 为分析行数 4（非原始 6）", identical(rmiss$n, 4L))
over_cols <- grep("Overall|合计", names(rmiss$table), value = TRUE)
row_m <- rmiss$table[trimws(as.character(rmiss$table[[1]])) == "score", , drop = FALSE]
chk("Table1 分组缺失：合计列排除 by 缺失行（均值 11.00 (1.15)）",
    length(over_cols) >= 1 && nrow(row_m) >= 1 &&
      grepl("11\\.00 \\(1\\.15\\)", as.character(row_m[[over_cols[1]]][1])))
chk("Table1 分组缺失：合计不包含缺失组的 100",
    !any(grepl("100|40\\.67", unlist(rmiss$table))))
chk("Table1 分组缺失：notes 说明排除行", any(grepl("分组缺失的 2 行已排除", unlist(rmiss$notes))))
rmiss_b <- .ggspec_table1_base(d_miss, vars = "score", by = "arm", st = st_m,
                               addP = TRUE, includeOverall = TRUE, digits = 2L, note = "")
chk("Table1 base 分组缺失：n=4", identical(rmiss_b$n, 4L))
chk("Table1 base 分组缺失：合计均值 = 11.00 (1.15)",
    grepl("11\\.00 \\(1\\.15\\)", rmiss_b$table[["合计"]][rmiss_b$table[["特征"]] == "score"]))
chk("Table1 base 分组缺失：合计不含缺失 by 值",
    !any(grepl("100|40\\.67", unlist(rmiss_b$table))))
# 单组（无分组）不受影响：仍包含所有行
r_no <- .ggspec_table1(d_miss, vars = "score", by = "", statId = "mean_sd", addP = FALSE)
chk("Table1 无分组：n 仍为 6", identical(r_no$n, 6L))
chk("Table1 无分组：总体均值仍含所有非缺失 score（40.67）",
    any(grepl("40\\.67", unlist(r_no$table))))
r_no_b <- .ggspec_table1_base(d_miss, vars = "score", by = "", st = st_m,
                              addP = FALSE, includeOverall = FALSE, digits = 2L, note = "")
chk("Table1 base 无分组：n 仍为 6 且均值 40.67",
    identical(r_no_b$n, 6L) &&
      grepl("40\\.67", r_no_b$table[["合计"]][r_no_b$table[["特征"]] == "score"]))

# ============================================================
# P2-10 Cramér's V 用未校正 Pearson χ²
# ============================================================
mat_v <- matrix(c(10, 20, 30, 40), 2)
chk("Cramér's V：未校正 χ² 公式（0.089087）", near(.stats_cramers_v(mat_v), 0.089087, 1e-5))
d_v <- expand_tab(mat_v, c("r1", "r2"), c("c1", "c2"))
rv <- .ggspec_stats_test(d_v, y = "a", group = "b", method = "chisq.test")
chk("Cramér's V：后端结果未校正", near(rv$estimate, 0.089087, 1e-5) &&
      identical(rv$estimateName, "Cramér's V"))

# ============================================================
# P2-11 期望频数 < 5：2×2 默认 Fisher；r×c 默认模拟卡方；保留 expected/警告信息
# ============================================================
mat_small <- rbind(c(8, 3), c(1, 5))
dimnames(mat_small) <- list(c("x", "y"), c("c1", "c2"))
d_small <- expand_tab(mat_small, c("x", "y"), c("c1", "c2"))
ref_f <- stats::fisher.test(mat_small)
rsm <- .ggspec_stats_test(d_small, y = "a", group = "b", method = "chisq.test")
chk("小期望 2×2：默认 p 改用 Fisher 精确检验（≈0.0498）",
    near(rsm$p, ref_f$p.value, 1e-10) && rsm$p < 0.05)
chk("小期望 2×2：自动方法也使用 Fisher",
    near(.ggspec_stats_test(d_small, y = "a", group = "b")$p, ref_f$p.value, 1e-10))
chk("小期望 2×2：notes 保留期望频数信息并说明 Fisher",
    any(grepl("期望频数 < 5", unlist(rsm$notes))) &&
      any(grepl("Fisher", unlist(rsm$notes))))
chk("小期望 2×2：extra 含 expected / minExpected / smallExpected / pMethod",
    is.matrix(rsm$extra$expected) && length(rsm$extra$expected) == 4 &&
      rsm$extra$minExpected < 5 && isTRUE(rsm$extra$smallExpected) &&
      identical(rsm$extra$pMethod, "fisher.test") && nzchar(rsm$extra$warning))
chk("小期望 2×2：顶层 pMethod/expected/warnings 也可供 UI 使用",
    identical(rsm$pMethod, "fisher.test") && is.matrix(rsm$expected) &&
      length(rsm$warnings) >= 1 && nzchar(rsm$warnings[[1]]))
chk("小期望 2×2：estimate/statistic/df/p 均为标量",
    length(rsm$estimate) == 1 && length(rsm$statistic) == 1 &&
      length(rsm$df) == 1 && length(rsm$p) == 1)
chk("小期望 2×2：Cramér's V 仍未校正",
    near(rsm$estimate, .stats_cramers_v(mat_small), 1e-12) &&
      near(rsm$estimate, 0.5367394, 1e-5))
ev_sm <- run_code(rsm$code, d_small)
chk("小期望 2×2：生成代码可执行且复现 Fisher p",
    !inherits(ev_sm, "error") && near(ev_sm$p.value, rsm$p, 1e-12))

# r×c 小期望：Monte Carlo 模拟卡方（固定种子，app 与代码一致）
mat_sim <- matrix(c(8, 1, 2, 3, 5, 7), nrow = 2)
chk("r×c 测试数据确实存在期望频数 < 5",
    any(suppressWarnings(stats::chisq.test(mat_sim)$expected) < 5))
d_sim <- expand_tab(mat_sim, c("x", "y"), c("c1", "c2", "c3"))
rsim <- .ggspec_stats_test(d_sim, y = "a", group = "b", method = "chisq.test")
chk("小期望 r×c：改用 Monte Carlo 模拟卡方",
    identical(rsim$extra$pMethod, "simulated.chisq") && isTRUE(rsim$extra$smallExpected))
chk("小期望 r×c：p 有限且 notes 说明模拟",
    length(rsim$p) == 1 && is.finite(rsim$p) &&
      any(grepl("模拟", unlist(rsim$notes))))
chk("小期望 r×c：extra$expected 保留完整矩阵且 warning 非空",
    is.matrix(rsim$extra$expected) && length(rsim$extra$expected) == 6 &&
      nzchar(rsim$extra$warning))
chk("小期望 r×c：生成代码显式模拟与固定种子",
    grepl("simulate.p.value = TRUE", rsim$code, fixed = TRUE) &&
      grepl("set.seed(", rsim$code, fixed = TRUE))
ev_sim <- run_code(rsim$code, d_sim)
chk("小期望 r×c：生成代码可执行且复现 p",
    !inherits(ev_sim, "error") && near(ev_sim$p.value, rsim$p, 1e-12))

# 期望频数充足时仍为常规 Pearson 卡方
d_big <- expand_tab(mat_v, c("r1", "r2"), c("c1", "c2"))
rbig <- .ggspec_stats_test(d_big, y = "a", group = "b", method = "chisq.test")
chk("期望充足：保持常规卡方并记录 pMethod",
    identical(rbig$extra$pMethod, "chisq.test") && isFALSE(rbig$extra$smallExpected) &&
      near(rbig$p, suppressWarnings(stats::chisq.test(mat_v)$p.value), 1e-10))

# ============================================================
# P2-12 ANOVA / Kruskal-Wallis 两两比较使用 Holm 校正
# ============================================================
d_holm <- data.frame(
  y = c(1, 11, 7,  2, 1, 6,  14, 8, 15),
  g = factor(rep(c("A", "B", "C"), each = 3))
)
rah <- .ggspec_stats_test(d_holm, y = "y", group = "g", method = "aov")
ref_ah <- summary(stats::aov(y ~ g, data = d_holm))[[1]]
chk("ANOVA 整体 p≈0.069（不显著）",
    near(rah$p, ref_ah[["Pr(>F)"]][1], 1e-8) && rah$p > 0.05 && rah$p < 0.09)
raw_none <- stats::pairwise.t.test(d_holm$y, d_holm$g,
                                   p.adjust.method = "none", pool.sd = FALSE)$p.value
chk("测试数据：未校正两两 p 有 <0.05（B-C≈0.0298）",
    any(raw_none < 0.05, na.rm = TRUE))
chk("ANOVA 两两 p：全部为 Holm 校正后且不显著（无 <0.05 星）",
    length(rah$pairs) == 3 && all(vapply(rah$pairs, function(p) p$p >= 0.05, logical(1))))
holm_ref <- stats::pairwise.t.test(d_holm$y, d_holm$g,
                                   p.adjust.method = "holm", pool.sd = FALSE)$p.value
chk("ANOVA 两两 p：与 pairwise.t.test(holm) 一致",
    near(sort(vapply(rah$pairs, function(p) p$p, numeric(1))),
         sort(as.numeric(holm_ref[!is.na(holm_ref)])), 1e-10))
chk("ANOVA notes 说明 Holm 校正", any(grepl("Holm", unlist(rah$notes))))

rkh <- .ggspec_stats_test(d_holm, y = "y", group = "g", method = "kruskal.test")
kw_ref <- suppressWarnings(stats::pairwise.wilcox.test(d_holm$y, d_holm$g,
                                                       p.adjust.method = "holm")$p.value)
chk("Kruskal-Wallis 两两 p：与 pairwise.wilcox.test(holm) 一致",
    length(rkh$pairs) == length(kw_ref[!is.na(kw_ref)]) &&
      near(sort(vapply(rkh$pairs, function(p) p$p, numeric(1))),
           sort(as.numeric(kw_ref[!is.na(kw_ref)])), 1e-10))
chk("Kruskal-Wallis notes 说明 Holm 校正", any(grepl("Holm", unlist(rkh$notes))))

# ============================================================
# P2-13 括号 + 文字混合显著性标注：按原始顺序统一 y，不重叠
# ============================================================
META <- meta_build_lookup(ggspec_build_meta())
tmp <- file.path(tempdir(), paste0("review-stats-", as.integer(Sys.time())))
dir.create(tmp, showWarnings = FALSE, recursive = TRUE)
STATE <- list(data_store = DataStore, pin_store = Pins, edit_store = EditStore,
              raw_data = NULL, plot_dir = tmp)
spec_box <- list(
  data = list(source = list(type = "dataset", name = "iris")),
  layers = list(list(geom = "boxplot", stat = "", position = list(type = "", params = list()),
                     aes = list(x = list(map = "Species"), y = list(map = "Sepal.Length")),
                     params = list(), aesParams = list())),
  scales = list(), labs = list(title = "L3 混合标注"),
  theme = list(base = "classic", args = list(), elements = list())
)
marks_mix <- list(
  list(kind = "bracket", group1 = "setosa", group2 = "versicolor", label = "**"),
  list(kind = "text", group1 = "setosa", group2 = "virginica", label = "p = 0.01"),
  list(kind = "bracket", group1 = "versicolor", group2 = "virginica", label = "*")
)
spec_mix <- spec_box
spec_mix$sigMarks <- marks_mix
d_iris <- ggspec_resolve_data(spec_mix, STATE)
pos_mix <- .ggspec_sig_positions(d_iris, "Sepal.Length", length(marks_mix),
                                 spec = spec_mix, x_col = "Species")
ys_mix <- .ggspec_sig_mark_ys(marks_mix, pos_mix)
chk("混合标注：按原始顺序预计算 y（start, +step, +2step）",
    length(ys_mix) == 3 &&
      near(ys_mix, pos_mix$start + pos_mix$step * (0:2), 1e-10))
gen_mix <- tryCatch(spec_to_code(spec_mix, META, STATE), error = function(e) e)
chk("混合标注：代码生成成功", !inherits(gen_mix, "error"))
if (!inherits(gen_mix, "error")) {
  code_mix <- gen_mix$code
  lines_mix <- strsplit(code_mix, "\n", fixed = TRUE)[[1]]
  bracket_line <- grep("ggsignif::geom_signif", lines_mix, value = TRUE)
  text_line <- grep("ggpubr::stat_pvalue_manual", lines_mix, value = TRUE)
  ann_lines <- grep('annotate\\("text"', lines_mix, value = TRUE)
  parse_nums <- function(text) {
    if (!length(text)) return(numeric(0))
    nums <- regmatches(text, gregexpr("-?[0-9]+\\.?[0-9]*(?:[eE][+-]?[0-9]+)?", text, perl = TRUE))
    as.numeric(unlist(nums))
  }
  parse_vec <- function(line, key) {
    m <- regmatches(line, regexpr(paste0(key, " = c\\([^)]*\\)"), line))
    if (!length(m)) return(numeric(0))
    parse_nums(sub(paste0("^.*", key, " = c\\("), "", m))
  }
  n_bracket <- sum(vapply(marks_mix, function(m) identical(m$kind, "bracket"), logical(1)))
  bracket_y <- if (length(bracket_line)) parse_vec(bracket_line[1], "y_position") else numeric(0)
  text_y <- if (length(text_line)) parse_vec(text_line[1], "y\\.position") else numeric(0)
  ann_y <- vapply(ann_lines, function(l) {
    m <- regmatches(l, regexpr("y = -?[0-9]+\\.?[0-9]*(?:[eE][+-]?[0-9]+)?", l, perl = TRUE))
    if (!length(m)) return(NA_real_)
    parse_nums(m)[1]
  }, numeric(1))
  if (!length(bracket_y) && length(ann_y)) bracket_y <- ann_y[seq_len(n_bracket)]
  if (!length(text_y) && length(ann_y) > n_bracket) text_y <- ann_y[-seq_len(n_bracket)]
  else if (!length(text_y) && length(ann_y) && !length(bracket_line)) text_y <- ann_y
  chk("混合标注：括号 y 使用全局序号 1、3（start、start+2step）",
      length(bracket_y) == 2 && near(bracket_y, ys_mix[c(1, 3)], 1e-8))
  chk("混合标注：文字 y 使用全局序号 2（start+step）",
      length(text_y) == 1 && near(text_y, ys_mix[2], 1e-8))
  all_y <- c(bracket_y, text_y)
  chk("混合标注：三个 y 互不重叠", length(all_y) == 3 &&
        length(unique(round(all_y, 8))) == 3)
  lim_line <- regmatches(code_mix, regexpr("limits = c\\([^)]*\\)", code_mix))
  lim_nums <- parse_nums(sub("^.*limits = c\\(", "", lim_line))
  chk("混合标注：y 轴上限覆盖统一序列的最大 y",
      length(lim_nums) == 2 && lim_nums[2] > max(all_y) &&
        lim_nums[1] <= min(d_iris$Sepal.Length))
}

# ============================================================
# P2-15 Fisher r×c estimate、Spearman df、stats_suggest 方法建议
# ============================================================
rf_rxc <- .ggspec_stats_test(d_sim, y = "a", group = "b", method = "fisher.test")
chk("Fisher r×c：p 与 fisher.test 一致",
    near(rf_rxc$p, stats::fisher.test(mat_sim)$p.value, 1e-12))
chk("Fisher r×c：estimate 是标量 NA（非 numeric(0)）",
    length(rf_rxc$estimate) == 1 && is.na(rf_rxc$estimate) &&
      identical(rf_rxc$estimateName, "odds ratio"))
chk("Fisher r×c：statistic/df/p/n 均为标量",
    length(rf_rxc$statistic) == 1 && length(rf_rxc$df) == 1 &&
      length(rf_rxc$p) == 1 && length(rf_rxc$n) == 1)

rf_2x2 <- .ggspec_stats_test(d_small, y = "a", group = "b", method = "fisher.test")
chk("Fisher 2×2：estimate 为标量 odds ratio 并与 fisher.test 一致",
    length(rf_2x2$estimate) == 1 &&
      near(rf_2x2$estimate, as.numeric(stats::fisher.test(mat_small)$estimate), 1e-10) &&
      identical(rf_2x2$estimateName, "odds ratio"))

d_sp <- data.frame(x = 1:8, y = c(2, 4, 5, 4, 5, 7, 8, 9))
rsp <- .ggspec_stats_test(d_sp, y = "y", x = "x", method = "cor.test.spearman")
ref_sp <- suppressWarnings(stats::cor.test(d_sp$x, d_sp$y, method = "spearman"))
chk("Spearman：rho/p 正确，df 为标量 NA（非 numeric(0)）",
    near(rsp$estimate, as.numeric(ref_sp$estimate), 1e-10) &&
      near(rsp$p, ref_sp$p.value, 1e-10) &&
      length(rsp$df) == 1 && is.na(rsp$df))
chk("Spearman：所有数值字段均为标量",
    length(rsp$statistic) == 1 && length(rsp$estimate) == 1 &&
      length(rsp$p) == 1 && length(rsp$n) == 1)
if (requireNamespace("jsonlite", quietly = TRUE)) {
  js_f <- as.character(jsonlite::toJSON(rf_rxc, auto_unbox = TRUE, null = "null", na = "null"))
  js_s <- as.character(jsonlite::toJSON(rsp, auto_unbox = TRUE, null = "null", na = "null"))
  chk("JSON：Fisher r×c 无空数组字段",
      !grepl('"estimate":\\[\\]', js_f) && !grepl('"df":\\[\\]', js_f))
  chk("JSON：Spearman 无空 df 数组", !grepl('"df":\\[\\]', js_s))
} else {
  cat("[SKIP] JSON 标量字段回归：未安装 jsonlite\n")
}

d_sug <- data.frame(
  num = c(1, 2, 3, 4, 5, 6, 7, 8),
  num2 = c(2, 4, 5, 4, 5, 7, 8, 9),
  g = factor(rep(c("A", "B"), 4)),
  cat = rep(c("x", "y"), each = 4),
  stringsAsFactors = FALSE
)
sug <- .ggspec_stats_suggest(d_sug)
sug_ids <- vapply(sug$methods, function(m) m$id, character(1))
chk("stats_suggest：含 chisq.test", "chisq.test" %in% sug_ids)
chk("stats_suggest：含 Fisher", "fisher.test" %in% sug_ids)
chk("stats_suggest：数值+两水平分组时含 t.test.paired", "t.test.paired" %in% sug_ids)
chk("stats_suggest：含常用独立检验与相关推荐",
    all(c("t.test", "wilcox.test", "aov", "kruskal.test", "cor.test",
          "cor.test.spearman") %in% sug_ids))
iris_ids <- vapply(.ggspec_stats_suggest(iris)$methods, function(m) m$id, character(1))
chk("stats_suggest：iris 三组分类不推荐配对 t、单分类不推荐卡方",
    !("t.test.paired" %in% iris_ids) && !("chisq.test" %in% iris_ids))

# P2-17 后端校验：数值变量与分组变量不能为同一列；相关两变量不能相同
d_same <- data.frame(score = 1:8, g = factor(rep(c("A", "B"), 4)))
e_same <- tryCatch(.ggspec_stats_test(d_same, y = "score", group = "score"),
                   error = function(e) e)
chk("P2-17：y 与 group 相同列明确报错",
    inherits(e_same, "error") && grepl("同一列|不能相同|不能是同一", conditionMessage(e_same)))
e_corr_same <- tryCatch(.ggspec_stats_test(d_same, y = "score", x = "score"),
                        error = function(e) e)
chk("P2-17：相关分析 x 与 y 相同列明确报错",
    inherits(e_corr_same, "error") &&
      grepl("同一列|不能相同|不能是同一", conditionMessage(e_corr_same)))

# ============================================================
# 复审补充：Monte Carlo df、配对方向、非语法列名、Fisher 无限 OR、顶层字段
# ============================================================
cat("\n--- 复审补充回归 ---\n")

# 配对 t：t 与 d_z 同向（第二水平 - 第一水平）
chk("配对：t 与 d_z 同号且 |t| = d_z * sqrt(k)",
    r0$statistic > 0 && r0$estimate > 0 &&
      near(abs(r0$statistic), r0$estimate * sqrt(r0$extra$k), 1e-6))
chk("配对：生成代码的 t 与 app 同号且一致",
    !inherits(ev0, "error") && as.numeric(ev0$statistic) > 0 &&
      near(as.numeric(ev0$statistic), r0$statistic, 1e-6))

# r×c 小期望 Monte Carlo：df 应为 (r-1)(c-1)，app 与生成代码一致
chk("MC 卡方：app df = (r-1)(c-1) = 2", length(rsim$df) == 1 && near(rsim$df, 2, 1e-12))
if (!inherits(ev_sim, "error")) {
  chk("MC 卡方：生成代码 parameter 显式恢复为 2",
      near(as.numeric(ev_sim$parameter), 2, 1e-12) && near(ev_sim$p.value, rsim$p, 1e-12))
} else {
  chk("MC 卡方：生成代码可执行且 parameter 为 2", FALSE)
}

# 统计生成代码：非语法列名（空格等）仍可解析执行，且与 app 结果一致
d_pair_ns <- data.frame(
  check.names = FALSE,
  "blood pressure" = c(1, 2, 3, 4, 5, 6, 2, 4, 6, 8, 11, 13),
  "group arm" = factor(rep(c("pre", "post"), each = 6)))
rp_ns <- .ggspec_stats_test(d_pair_ns, y = "blood pressure", group = "group arm",
                            method = "t.test.paired")
ev_pns <- run_env(rp_ns$code, d_pair_ns)
chk("非语法列名：配对 t 生成代码可执行并复现 t/p",
    is.null(ev_pns$error) && near(as.numeric(ev_pns$value$statistic), rp_ns$statistic, 1e-8) &&
      near(ev_pns$value$p.value, rp_ns$p, 1e-12))
rt_ns <- .ggspec_stats_test(d_pair_ns, y = "blood pressure", group = "group arm",
                            method = "t.test")
ev_tns <- run_env(rt_ns$code, d_pair_ns)
chk("非语法列名：独立 t 生成代码可执行并复现 p",
    is.null(ev_tns$error) && near(ev_tns$value$p.value, rt_ns$p, 1e-12))
rw_ns <- .ggspec_stats_test(d_pair_ns, y = "blood pressure", group = "group arm",
                            method = "wilcox.test")
ev_wns <- run_env(rw_ns$code, d_pair_ns)
chk("非语法列名：Wilcoxon 生成代码可执行并复现 p",
    is.null(ev_wns$error) && near(ev_wns$value$p.value, rw_ns$p, 1e-12))

d_ns3 <- data.frame(
  check.names = FALSE,
  "blood pressure" = c(1, 2, 3, 4, 5, 6, 2, 4, 6, 8, 11, 13, 3, 5, 7, 9, 12, 15),
  "group arm" = factor(rep(c("pre", "post", "third"), each = 6)),
  "out come" = c(0, 1, 0, 1, 1, 0, 1, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1, 1),
  "x value" = (1:18)^1.2)
ra_ns <- .ggspec_stats_test(d_ns3, y = "blood pressure", group = "group arm", method = "aov")
ev_ans <- run_env(ra_ns$code, d_ns3)
chk("非语法列名：ANOVA 生成代码可执行并复现整体 p",
    is.null(ev_ans$error) && near(summary(ev_ans$env$fit)[[1]][["Pr(>F)"]][1], ra_ns$p, 1e-12))
rk_ns <- .ggspec_stats_test(d_ns3, y = "blood pressure", group = "group arm",
                            method = "kruskal.test")
ev_kns <- run_env(rk_ns$code, d_ns3)
chk("非语法列名：Kruskal 生成代码可执行并复现 p",
    is.null(ev_kns$error) && near(ev_kns$value$p.value, rk_ns$p, 1e-12))
rc_ns <- .ggspec_stats_test(d_ns3, y = "blood pressure", x = "x value", method = "cor.test")
ev_cns <- run_env(rc_ns$code, d_ns3)
chk("非语法列名：相关分析生成代码可执行并复现 p",
    is.null(ev_cns$error) && near(ev_cns$value$p.value, rc_ns$p, 1e-12))

# 回归：非语法列名不再让公式解析失败/生成代码失效
rlm_ns <- .ggspec_reg_fit(d_ns3, y = "blood pressure", xs = c("x value", "group arm"),
                          method = "lm")
ev_lmns <- run_env(rlm_ns$code, d_ns3)
chk("非语法列名：lm 拟合成功且生成代码系数/CI 与 app 一致",
    is.null(ev_lmns$error) &&
      near(stats::coef(ev_lmns$env$fit), as.numeric(rlm_ns$coefs$estimate), 1e-4) &&
      near(stats::confint(ev_lmns$env$fit),
           as.matrix(rlm_ns$coefs[, c("ciLow", "ciHigh")]), 1e-4))
rlg_ns <- .ggspec_reg_fit(d_ns3, y = "out come", xs = c("x value", "group arm"),
                          method = "logistic")
ev_lgns <- run_env(rlg_ns$code, d_ns3)
chk("非语法列名：logistic 生成代码可执行、因子水平与系数一致",
    is.null(ev_lgns$error) &&
      grepl('df[["group arm"]] <- factor', rlg_ns$code, fixed = TRUE) &&
      near(stats::coef(ev_lgns$env$fit), as.numeric(rlg_ns$coefs$estimate), 1e-4))
d_ns_vif <- d_ns3
d_ns_vif[["num two"]] <- sin(1:18)
rvif_ns <- tryCatch(.ggspec_reg_fit(d_ns_vif, y = "blood pressure", xs = c("x value", "num two"),
                                    method = "lm"), error = function(e) e)
chk("非语法列名：数值自变量共线性诊断路径可运行", !inherits(rvif_ns, "error") && isTRUE(rvif_ns$ok))

# Fisher：2×2 零格 → 无穷 OR 保留并说明；r×c 才是真正无单一 OR
d_inf <- data.frame(a = rep(c("r1", "r2"), 2), b = rep(c("c1", "c2"), each = 2))[rep(1:4, c(8, 0, 0, 5)), ]
r_inf <- .ggspec_stats_test(d_inf, y = "a", group = "b", method = "fisher.test")
chk("Fisher：2×2 零格的无限 OR 保留为 Inf 并明确说明",
    length(r_inf$estimate) == 1 && is.infinite(r_inf$estimate) && r_inf$estimate > 0 &&
      isTRUE(r_inf$extra$infiniteOddsRatio) && isTRUE(r_inf$extra$oddsRatio) &&
      any(grepl("无穷大|Inf", unlist(r_inf$notes))))
chk("Fisher：r×c 才记为 NA 并说明无单一 OR",
    is.na(rf_rxc$estimate) && isFALSE(rf_rxc$extra$infiniteOddsRatio) &&
      any(grepl("r×c", unlist(rf_rxc$notes))))

# 顶层 pMethod / warnings 字段对所有检验统一存在
chk("顶层字段：显式 Fisher 也有 pMethod/warnings",
    identical(rf_rxc$pMethod, "fisher.test") && identical(rf_2x2$pMethod, "fisher.test") &&
      "warnings" %in% names(rf_rxc) && is.list(rf_rxc$warnings))
chk("顶层字段：配对 t 也有 pMethod/warnings",
    identical(r0$pMethod, "t.test.paired") && "warnings" %in% names(r0) && is.list(r0$warnings))

# sig.R：显式重复 yPos 沿 +step 稳定避让，仍保持原始顺序且 y 上限覆盖
pos_sig <- .ggspec_sig_positions(d_iris, "Sepal.Length", 3, spec = spec_box, x_col = "Species")
S_sig <- pos_sig$start; T_sig <- pos_sig$step
marks_dup <- list(
  list(kind = "text", group1 = "setosa", group2 = "virginica", label = "p = 0.02",
       yPos = S_sig + T_sig),
  list(kind = "bracket", group1 = "setosa", group2 = "versicolor", label = "**",
       yPos = S_sig + T_sig))
ys_dup <- .ggspec_sig_mark_ys(marks_dup, pos_sig)
chk("标注去重：重复显式 yPos 第二个沿 +step 避让且顺序保持",
    length(ys_dup) == 2 && near(ys_dup[1], S_sig + T_sig, 1e-12) &&
      near(ys_dup[2], S_sig + 2 * T_sig, 1e-12) && !anyDuplicated(round(ys_dup, 8)))
spec_dup <- spec_box
spec_dup$sigMarks <- marks_dup
lines_dup <- .ggspec_sig_lines(spec_dup, marks_dup, d_iris)
bline <- grep("ggsignif::geom_signif", lines_dup, value = TRUE)
tline <- grep("stat_pvalue_manual", lines_dup, value = TRUE)
chk("标注去重：括号与文字图层使用不同 y，且与统一向量一致",
    length(bline) == 1 && length(tline) == 1 &&
      grepl(paste0("y_position = c(", format(ys_dup[2], trim = TRUE), ")"), bline, fixed = TRUE) &&
      grepl(paste0("y.position = c(", format(ys_dup[1], trim = TRUE), ")"), tline, fixed = TRUE))
marks_auto <- list(
  list(kind = "bracket", group1 = "setosa", group2 = "versicolor", label = "**"),
  list(kind = "text", group1 = "setosa", group2 = "virginica", label = "p = 0.02"),
  list(kind = "bracket", group1 = "versicolor", group2 = "virginica", label = "*"))
chk("标注去重：无显式 yPos 时仍按原始序号 start + step*(i-1)",
    near(.ggspec_sig_mark_ys(marks_auto, pos_sig),
         S_sig + T_sig * (0:2), 1e-12))

# Table1：Date/POSIXct 明确拒绝，不静默分类、不崩溃；按变量取消选择后正常
d_date_t1 <- data.frame(score = c(10, 12, 12, 10, 7, 8, 9, 11),
                        arm = factor(rep(c("A", "B"), each = 4)),
                        visit = as.Date("2026-01-01") + rep(1:4, 2))
e_date_t1 <- tryCatch(.ggspec_table1(d_date_t1, vars = c("visit", "score"), by = "arm",
                                     statId = "mean_sd", addP = TRUE), error = function(e) e)
chk("Table1 Date：明确拒绝并指出列名，不静默当分类",
    inherits(e_date_t1, "error") && grepl("暂不支持日期/时间列", conditionMessage(e_date_t1)) &&
      grepl("visit", conditionMessage(e_date_t1), fixed = TRUE))
ok_date_excluded <- tryCatch(.ggspec_table1(d_date_t1, vars = "score", by = "arm",
                                            statId = "mean_sd", addP = TRUE), error = function(e) e)
chk("Table1 Date：取消选择日期列后可正常生成", !inherits(ok_date_excluded, "error") && isTRUE(ok_date_excluded$ok))
e_base_date <- tryCatch(.ggspec_table1_base(d_date_t1, vars = c("visit", "score"), by = "arm",
                                            st = st_m, addP = TRUE, includeOverall = FALSE,
                                            digits = 2L, note = ""), error = function(e) e)
chk("Table1 Date：直接 base 引擎同样明确拒绝", inherits(e_base_date, "error") &&
      grepl("暂不支持日期/时间列", conditionMessage(e_base_date)))
d_posix_t1 <- d_date_t1
d_posix_t1$visit <- as.POSIXct("2026-01-01 08:00:00", tz = "UTC") + rep(1:4, 2) * 3600
e_posix_t1 <- tryCatch(.ggspec_table1(d_posix_t1, vars = c("visit", "score"), by = "arm",
                                      statId = "mean_sd", addP = TRUE), error = function(e) e)
chk("Table1 POSIXct：明确拒绝而非崩溃于内部错误",
    inherits(e_posix_t1, "error") && grepl("暂不支持日期/时间列", conditionMessage(e_posix_t1)) &&
      grepl("visit", conditionMessage(e_posix_t1), fixed = TRUE))

# Table1：gtsummary 与 base 逐变量同检验、同原始 p；生成代码同口径
x_out <- c(45, 19.77, 21.56, 20.07, 20.13, 21.72, 12, 18.73, 21.51, 21.75, 23.42, 22.56, 22.6, 22.31, 21.64, 23.99)
d_outp <- data.frame(score = x_out, arm = factor(c("A", rep("B", 7), "A", rep("B", 7))))
st_m <- .ggspec_t1_stat_by_id("mean_sd")
rb_out <- .ggspec_table1_base(d_outp, vars = "score", by = "arm", st = st_m, addP = TRUE,
                              includeOverall = FALSE, digits = 2L, note = "")
p_t_out <- as.numeric(stats::t.test(score ~ arm, data = d_outp)$p.value)
chk("Table1 base：两独立组用 Welch t，raw p 与 t.test 一致",
    near(rb_out$pValues$score, p_t_out, 1e-12))
if (.ggspec_has_pkg("gtsummary")) {
  rg_out <- .ggspec_table1(d_outp, vars = "score", by = "arm", statId = "mean_sd",
                           addP = TRUE, includeOverall = FALSE)
  chk("Table1 gtsummary：显式 t.test，不再默认 Wilcoxon 翻转结论",
      identical(rg_out$engine, "gtsummary") &&
        near(rg_out$pValues$score, p_t_out, 1e-12) &&
        grepl('list("t.test")', rg_out$code, fixed = TRUE))
  ev_out <- run_env(rg_out$code, d_outp, dir = tempdir())
  raw_gts_out <- if (!inherits(ev_out$error, "error") || is.null(ev_out$error)) {
    tryCatch(get("tbl", envir = ev_out$env)$table_body$p.value, error = function(e) NA_real_)
  } else NA_real_
  raw_gts_out <- raw_gts_out[!is.na(raw_gts_out)]
  chk("Table1 gtsummary：生成代码可执行且 raw p 与 app/base 一致",
      is.null(ev_out$error) && length(raw_gts_out) == 1 && near(raw_gts_out[1], p_t_out, 1e-10))

  set.seed(9)
  d_mixp <- data.frame(score = rnorm(30, rep(c(0, 1, 3), each = 10)),
                       arm = factor(rep(c("a", "b", "c"), each = 10)),
                       sex = rep(c("M", "F"), 15),
                       flag = rep(c(TRUE, FALSE), each = 15))
  rg_mix <- .ggspec_table1(d_mixp, vars = c("score", "sex", "flag"), by = "arm",
                           statId = "mean_sd", addP = TRUE, includeOverall = TRUE)
  rb_mix <- .ggspec_table1_base(d_mixp, vars = c("score", "sex", "flag"), by = "arm", st = st_m,
                                addP = TRUE, includeOverall = TRUE, digits = 2L, note = "")
  p_oneway <- stats::oneway.test(score ~ arm, data = d_mixp)$p.value
  p_chisq_sex <- suppressWarnings(stats::chisq.test(table(d_mixp$sex, d_mixp$arm))$p.value)
  chk("Table1 多组：gtsummary 与 base 的连续/分类 raw p 完全一致（Welch oneway / 卡方）",
      identical(rg_mix$engine, "gtsummary") &&
        near(rg_mix$pValues$score, p_oneway, 1e-12) &&
        near(rg_mix$pValues$score, rb_mix$pValues$score, 1e-12) &&
        near(rg_mix$pValues$sex, p_chisq_sex, 1e-12) &&
        near(rg_mix$pValues$sex, rb_mix$pValues$sex, 1e-12) &&
        near(rg_mix$pValues$flag, rb_mix$pValues$flag, 1e-12) &&
        grepl('"oneway.test"', rg_mix$code, fixed = TRUE))
  ev_mix <- run_env(rg_mix$code, d_mixp, dir = tempdir())
  raw_gts_mix <- if (is.null(ev_mix$error)) {
    tryCatch(as.numeric(get("tbl", envir = ev_mix$env)$table_body$p.value), error = function(e) numeric(0))
  } else numeric(0)
  raw_gts_mix <- raw_gts_mix[is.finite(raw_gts_mix)]
  chk("Table1 gtsummary 多组：生成代码 raw p 与 app 逐变量一致",
      is.null(ev_mix$error) && length(raw_gts_mix) == 3 &&
        near(raw_gts_mix, as.numeric(unlist(rg_mix$pValues[c("score", "sex", "flag")])), 1e-10))
} else {
  cat("[SKIP] Table1 gtsummary/base p 值一致性与显式检验回归：未安装 gtsummary\n")
}

# ============================================================
# 复审补充（2026-12-21）：estimateText / 公式特殊列名 / Table1 退化变量
# ============================================================
cat("\n--- 复审补充回归（2026-12-21）---\n")

# estimateText：所有结果统一标量字符串；无限 OR 在 JSON 中不再只剩 null
chk("estimateText：有限值/无限值/缺失格式化",
    identical(.stats_estimate_text(2.5), "2.5") &&
      identical(.stats_estimate_text(11.109166), "11.1092") &&
      identical(.stats_estimate_text(Inf), "Inf") &&
      identical(.stats_estimate_text(-Inf), "-Inf") &&
      identical(.stats_estimate_text(NA_real_), ""))
chk("estimateText：配对 t 结果带有限标量文本",
    length(r0$estimateText) == 1 && is.character(r0$estimateText) &&
      nzchar(r0$estimateText) && near(as.numeric(r0$estimateText), r0$estimate, 0.000051))
chk("estimateText：Fisher 无限 OR 保持数值 Inf 且 estimateText='Inf'",
    length(r_inf$estimate) == 1 && is.infinite(r_inf$estimate) &&
      identical(r_inf$estimateText, "Inf") &&
      isTRUE(r_inf$extra$infiniteOddsRatio))
chk("estimateText：r×c Fisher 无单一 OR 时为空字符串标量",
    identical(rf_rxc$estimateText, "") && is.na(rf_rxc$estimate))
if (requireNamespace("jsonlite", quietly = TRUE)) {
  js_resp <- json_response(list(ok = TRUE, result = r_inf))
  js_list <- jsonlite::fromJSON(rawToChar(js_resp$body), simplifyVector = FALSE)
  chk("estimateText：json_response 序列化后 estimate=null 但 estimateText='Inf' 可区分",
      is.null(js_list$result$estimate) && identical(js_list$result$estimateText, "Inf") &&
        isTRUE(js_list$result$extra$infiniteOddsRatio) &&
        grepl('"estimateText":"Inf"', rawToChar(js_resp$body), fixed = TRUE))
} else {
  cat("[SKIP] estimateText JSON 序列化回归：未安装 jsonlite\n")
}

# R 公式特殊列名 "." / "..1" / "..."：选择该列而不是 dot expansion / 报错
chk("公式特殊名分类：'.'/'..1'/'...' 用 df[[\"...\"]]，普通语法名保持原输出",
    .stats_is_formula_special(".") && .stats_is_formula_special("..1") &&
      .stats_is_formula_special("...") && !.stats_is_formula_special(".x") &&
      identical(.stats_formula_term("."), 'df[["."]]') &&
      identical(.stats_formula_term("..1"), 'df[["..1"]]') &&
      identical(.stats_formula_term("..."), 'df[["..."]]') &&
      identical(.stats_formula_term("x"), "x") &&
      identical(.reg_formula_term("."), 'df[["."]]') &&
      identical(.reg_df_col("..."), 'df[["..."]]'))

set.seed(31)
n_sp <- 24
d_sp <- data.frame("." = rnorm(n_sp, 10, 2),
                   "..1" = seq(-1, 1, length.out = n_sp),
                   "..." = factor(rep(c("a", "b", "c"), each = n_sp / 3)),
                   "extra" = rnorm(n_sp, 0, 100), check.names = FALSE)
ra_sp <- .ggspec_stats_test(d_sp, y = ".", group = "...", method = "aov")
ev_asp <- run_env(ra_sp$code, d_sp)
p_aov_sp <- summary(stats::aov(d_sp[["."]] ~ factor(d_sp[["..."]])))[[1]][["Pr(>F)"]][1]
chk("特殊列名 ANOVA：只使用所选 y='.'/group='...'，app 与生成代码均正确",
    near(ra_sp$p, p_aov_sp, 1e-12) && grepl('df[["."]]', ra_sp$code, fixed = TRUE) &&
      grepl('df[["..."]]', ra_sp$code, fixed = TRUE) &&
      is.null(ev_asp$error) &&
      near(summary(ev_asp$env$fit)[[1]][["Pr(>F)"]][1], p_aov_sp, 1e-12))
rk_sp <- .ggspec_stats_test(d_sp, y = ".", group = "...", method = "kruskal.test")
ev_ksp <- run_env(rk_sp$code, d_sp)
p_kw_sp <- stats::kruskal.test(d_sp[["."]], factor(d_sp[["..."]]))$p.value
chk("特殊列名 Kruskal：app 与生成代码均复现且不把 '.' 展开为全部列",
    near(rk_sp$p, p_kw_sp, 1e-12) && is.null(ev_ksp$error) &&
      near(ev_ksp$value$p.value, p_kw_sp, 1e-12) &&
      grepl('kruskal.test(df[["."]] ~ df[["..."]]', rk_sp$code, fixed = TRUE))
rc_sp <- .ggspec_stats_test(d_sp, y = ".", x = "..1", method = "cor.test")
ev_csp <- run_env(rc_sp$code, d_sp)
ct_sp <- stats::cor.test(d_sp[["."]], d_sp[["..1"]])
chk("特殊列名相关：app 与生成代码复现 r/p",
    near(rc_sp$p, ct_sp$p.value, 1e-12) && near(rc_sp$estimate, as.numeric(ct_sp$estimate), 1e-12) &&
      is.null(ev_csp$error) && near(ev_csp$value$p.value, ct_sp$p.value, 1e-12))

rlm_sp <- .ggspec_reg_fit(d_sp, y = ".", xs = "..1", method = "lm")
ev_lsp <- run_env(rlm_sp$code, d_sp)
ref_lsp <- stats::lm(d_sp[["."]] ~ d_sp[["..1"]])
chk("特殊列名 lm：y='.' 只按该列及所选 '..1' 拟合（2 系数），生成代码一致",
    isTRUE(rlm_sp$ok) && nrow(rlm_sp$coefs) == 2 &&
      near(rlm_sp$coefs$estimate, stats::coef(ref_lsp), 1e-4) &&
      is.null(ev_lsp$error) &&
      near(stats::coef(ev_lsp$env$fit), stats::coef(ref_lsp), 1e-4) &&
      grepl('fit <- lm(df[["."]] ~ df[["..1"]], data = df)', rlm_sp$code, fixed = TRUE))
rlm_sp2 <- .ggspec_reg_fit(d_sp, y = ".", xs = c("...", "..1"), method = "lm")
ev_lsp2 <- run_env(rlm_sp2$code, d_sp)
ref_lsp2 <- stats::lm(d_sp[["."]] ~ d_sp[["..."]] + d_sp[["..1"]])
chk("特殊列名 lm：'...'（三水平因子）与 '..1' 作为自变量不触发参数展开，4 系数一致且未纳入 extra",
    nrow(rlm_sp2$coefs) == 4 &&
      near(rlm_sp2$coefs$estimate, stats::coef(ref_lsp2), 1e-4) &&
      is.null(ev_lsp2$error) && near(stats::coef(ev_lsp2$env$fit), stats::coef(ref_lsp2), 1e-4))

set.seed(32)
n_spl <- 48
lp_spl <- rnorm(n_spl)
d_spl <- data.frame("." = lp_spl, "..1" = rnorm(n_spl),
                    "..." = factor(ifelse(stats::runif(n_spl) < stats::plogis(0.8 * lp_spl), "Yes", "No")),
                    "extra" = rnorm(n_spl), check.names = FALSE)
rlg_sp <- .ggspec_reg_fit(d_spl, y = "...", xs = c(".", "..1"), method = "logistic")
ev_lgsp <- run_env(rlg_sp$code, d_spl)
chk("特殊列名 logistic：结局 '...' 与自变量 '.'/'..1' 的 App 拟合和生成代码系数一致",
    isTRUE(rlg_sp$ok) && nrow(rlg_sp$coefs) == 3 &&
      is.null(ev_lgsp$error) &&
      near(stats::coef(ev_lgsp$env$fit), as.numeric(rlg_sp$coefs$estimate), 1e-4) &&
      grepl('df[["..."]] <- factor(df[["..."]], levels', rlg_sp$code, fixed = TRUE))
d_spv <- data.frame("." = rnorm(30), "..1" = rnorm(30), "..." = rnorm(30), check.names = FALSE)
rv_sp <- tryCatch(.ggspec_reg_fit(d_spv, y = ".", xs = c("..1", "..."), method = "lm"),
                  error = function(e) e)
chk("特殊列名：回归共线性诊断辅助公式不报错", !inherits(rv_sp, "error") && isTRUE(rv_sp$ok))

# Table1：退化分类/常量数值变量统一 p=NA、显示 —、pValues 保留键、诊断入 warnings/notes
set.seed(1)
n_deg <- 12
d_deg <- data.frame(score = rep(5, n_deg), arm = factor(rep(c("A", "B"), each = 6)))
d_deg$fac1 <- factor(rep("only", n_deg))
d_deg$fac1u <- factor(rep("only", n_deg), levels = c("only", "unused"))
d_deg$char1 <- "same"
d_deg$grp2 <- factor(rep(c("x", "y"), each = 6))
d_deg$facbin <- factor(rep(c("a", "b"), 6))
d_deg$num2 <- rep(c(1, 2, 3, 4, 5, 6), 2)
d_deg$num_sameBy <- rep(c(1, 2), each = 6)
vars_deg <- c("score", "fac1", "fac1u", "char1", "grp2", "facbin", "num2", "num_sameBy")
deg_names <- c("score", "fac1", "fac1u", "char1", "num_sameBy")
nondeg_names <- c("grp2", "facbin", "num2")
rb_deg <- .ggspec_table1_base(d_deg, vars = vars_deg, by = "arm", st = st_m,
                              addP = TRUE, includeOverall = FALSE, digits = 2L, note = "")
chk("Table1 base 退化：pValues 保留全部变量键且退化变量为 NA",
    setequal(names(rb_deg$pValues), vars_deg) &&
      all(vapply(deg_names, function(v) is.na(rb_deg$pValues[[v]]), logical(1))) &&
      all(vapply(nondeg_names, function(v) is.finite(rb_deg$pValues[[v]]), logical(1))))
chk("Table1 base 退化：退化变量 p 显示 —，warnings/notes 有诊断",
    all(rb_deg$table[["p 值"]][rb_deg$table[["特征"]] %in% deg_names] == "—") &&
      length(rb_deg$warnings) >= length(deg_names) &&
      any(grepl("退化变量未做检验", unlist(rb_deg$notes))))

if (.ggspec_has_pkg("gtsummary")) {
  rg_deg <- .ggspec_table1(d_deg, vars = vars_deg, by = "arm", statId = "mean_sd",
                           addP = TRUE, includeOverall = FALSE)
  p_col_deg <- grep("p", names(rg_deg$table), ignore.case = TRUE, value = TRUE)
  ev_deg <- run_env(rg_deg$code, d_deg, dir = tempdir())
  raw_deg <- if (is.null(ev_deg$error)) {
    tryCatch(as.numeric(get("tbl", envir = ev_deg$env)$table_body$p.value),
             error = function(e) numeric(0))
  } else numeric(0)
  chk("Table1 gtsummary 退化：单水平分类/常量数值 p=NA 且 pValues 保留全部键",
      identical(rg_deg$engine, "gtsummary") &&
        setequal(names(rg_deg$pValues), vars_deg) &&
        all(vapply(deg_names, function(v) is.na(rg_deg$pValues[[v]]), logical(1))) &&
        all(vapply(nondeg_names, function(v) is.finite(rg_deg$pValues[[v]]), logical(1))))
  chk("Table1 两引擎退化：非退化变量 p 一致、退化变量表格显示 —",
      all(vapply(nondeg_names, function(v) near(rg_deg$pValues[[v]], rb_deg$pValues[[v]], 1e-12),
                 logical(1))) &&
        length(p_col_deg) >= 1 &&
        all(rg_deg$table[[p_col_deg[1]]][trimws(as.character(rg_deg$table[[1]])) %in% deg_names] == "—"))
  chk("Table1 gtsummary 退化：add_p 诊断/退化说明进入 warnings 与 notes",
      length(rg_deg$warnings) >= length(deg_names) &&
        any(grepl("退化变量未做检验", unlist(rg_deg$notes))) &&
        any(grepl("observed|levels|constant|退化|至少 2|不足 2", unlist(rg_deg$warnings), ignore.case = TRUE)))
  chk("Table1 gtsummary 退化：生成代码可执行，raw p 仅非退化变量有限且与 app 一致",
      is.null(ev_deg$error) && length(raw_deg) == nrow(rg_deg$table) &&
        sum(!is.na(raw_deg)) == length(nondeg_names) &&
        near(raw_deg[!is.na(raw_deg)],
             as.numeric(unlist(rg_deg$pValues[nondeg_names])), 1e-12))
  d_alldeg <- data.frame(score = rep(5, n_deg), const = factor(rep("x", n_deg)),
                         arm = factor(rep(c("A", "B"), each = 6)))
  radeg <- .ggspec_table1(d_alldeg, vars = c("score", "const"), by = "arm",
                          statId = "mean_sd", addP = TRUE)
  chk("Table1 gtsummary 全退化：仍输出 p 列且全为 —/NA，键齐全",
      identical(radeg$engine, "gtsummary") && setequal(names(radeg$pValues), c("score", "const")) &&
        all(is.na(unlist(radeg$pValues))) &&
        any(grepl("p", names(radeg$table), ignore.case = TRUE)) &&
        all(radeg$table[[grep("p", names(radeg$table), ignore.case = TRUE)[1]]] == "—"))
} else {
  cat("[SKIP] Table1 gtsummary 退化变量回归：未安装 gtsummary\n")
}

cat(sprintf("\n===== 审查统计修复回归: %d 通过 / %d 失败 =====\n", pass, fail))
quit(status = if (fail > 0) 1L else 0L)
