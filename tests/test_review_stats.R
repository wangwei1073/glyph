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
ref0 <- stats::t.test(pre, post, paired = TRUE)
chk("配对(无缺失)：p 与配对 t 一致", near(r0$p, ref0$p.value, 1e-8))
chk("配对(无缺失)：t 与配对 t 一致", near(r0$statistic, as.numeric(ref0$statistic), 1e-6))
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
ref <- stats::t.test(pre[-3], post[-3], paired = TRUE)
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

cat(sprintf("\n===== 审查统计修复回归: %d 通过 / %d 失败 =====\n", pass, fail))
quit(status = if (fail > 0) 1L else 0L)
