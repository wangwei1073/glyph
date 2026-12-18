# Glyph - L2 统计检验
# 设计：
#   1) 统一出口：所有检验都归一化为「一行结论」+ 可复现代码
#   2) 自动选法：按变量角色（数值/分组）与组数自动推荐检验，同时允许手动指定
#   3) 假设提示：正态性 / 方差齐性 检查结果随结果一起返回，避免误用
#   4) 效应量：能算就算（Cohen's d / eta² / Cramér's V / r），缺失则 NA
#   5) 零硬依赖：只用 base R + stats；rstatix/effectsize 存在时用于交叉校验

## ---- 检验类型表 -------------------------------------------------------------
# 每个条目描述：需要什么变量角色、适用条件、R 函数
.stats_methods <- function() {
  list(
    list(id = "t.test",        label = "两独立样本 t 检验",   family = "mean",   n_group = 2,
         need = "numeric+group", desc = "比较两组均值（参数法，要求近似正态）"),
    list(id = "wilcox.test",   label = "Mann-Whitney U 检验", family = "mean",   n_group = 2,
         need = "numeric+group", desc = "两组位置差异（非参数，不要求正态）"),
    list(id = "t.test.paired", label = "配对 t 检验",         family = "mean",   n_group = 2, paired = TRUE,
         need = "numeric+group", desc = "同一样本两次测量（需配对）"),
    list(id = "aov",           label = "单因素方差分析",      family = "mean",   n_group = 3,
         need = "numeric+group", desc = "三组及以上均值比较（参数法）"),
    list(id = "kruskal.test",  label = "Kruskal-Wallis 检验", family = "mean",   n_group = 3,
         need = "numeric+group", desc = "三组及以上位置差异（非参数）"),
    list(id = "chisq.test",    label = "卡方检验（独立性）",  family = "count",  n_group = 2,
         need = "cat+cat",       desc = "两个分类变量的关联性"),
    list(id = "fisher.test",   label = "Fisher 精确检验",     family = "count",  n_group = 2,
         need = "cat+cat",       desc = "小样本下两分类变量关联"),
    list(id = "cor.test",      label = "Pearson 相关",        family = "corr",   n_group = 0,
         need = "numeric+numeric", desc = "两连续变量线性相关"),
    list(id = "cor.test.spearman", label = "Spearman 相关",   family = "corr",   n_group = 0,
         need = "numeric+numeric", desc = "两连续变量秩相关（非参数）")
  )
}

.stats_method_by_id <- function(id) {
  ms <- .stats_methods()
  for (m in ms) if (identical(m$id, id)) return(m)
  NULL
}

## ---- 假设检查 ---------------------------------------------------------------
# 返回 list(ok = TRUE/FALSE/NA, note = "文本")
.stats_check_normality <- function(x, max_n = 5000L) {
  x <- x[!is.na(x)]
  if (length(x) < 3) return(list(ok = NA, note = "样本量过小，无法判断"))
  if (length(x) > max_n) x <- sample(x, max_n)
  p <- tryCatch(stats::shapiro.test(x)$p.value, error = function(e) NA_real_)
  if (is.na(p)) return(list(ok = NA, note = "正态性检验失败"))
  list(ok = p > 0.05,
       note = sprintf("Shapiro-Wilk p = %.3g（%s）", p,
                      if (p > 0.05) "未拒绝正态" else "偏离正态，建议用非参数检验"))
}

.stats_check_variance <- function(groups) {
  if (length(groups) < 2) return(list(ok = NA, note = ""))
  p <- tryCatch(stats::bartlett.test(groups)$p.value, error = function(e) NA_real_)
  if (is.na(p)) return(list(ok = NA, note = "方差齐性检验失败"))
  list(ok = p > 0.05,
       note = sprintf("Bartlett p = %.3g（%s）", p,
                      if (p > 0.05) "方差齐" else "方差不齐，建议 Welch 或非参数"))
}

# 配对 t 检验：按原行序逐位置配对（第 k 个观测配成一对）。
# 不截断不等的组大小；不完整对（任一侧缺失）整对删除。
.stats_paired_series <- function(a, b) {
  if (length(a) != length(b)) {
    stop(sprintf("配对检验要求两个水平的观测数一致（%d vs %d），无法逐位置配对；请检查行序或改用独立样本检验",
                 length(a), length(b)))
  }
  ok <- !is.na(a) & !is.na(b)
  k <- sum(ok)
  if (k < 2) stop("配对检验需要至少 2 对完整观测")
  list(a = a[ok], b = b[ok], k = k, diff = b[ok] - a[ok],
       n_incomplete = length(a) - k)
}
.stats_cohen_d <- function(x, y) {
  x <- x[!is.na(x)]; y <- y[!is.na(y)]
  nx <- length(x); ny <- length(y)
  if (nx < 2 || ny < 2) return(NA_real_)
  sp <- sqrt(((nx - 1) * stats::var(x) + (ny - 1) * stats::var(y)) / (nx + ny - 2))
  if (!is.finite(sp) || sp == 0) return(NA_real_)
  (mean(x) - mean(y)) / sp
}

# eta²（方差分析效应量）
.stats_eta2 <- function(aov_fit) {
  a <- tryCatch(stats::anova(aov_fit), error = function(e) NULL)
  if (is.null(a) || nrow(a) < 1) return(NA_real_)
  ss <- a[["Sum Sq"]]
  if (length(ss) < 2) return(NA_real_)
  denom <- sum(ss, na.rm = TRUE)
  if (!is.finite(denom) || denom == 0) return(NA_real_)
  ss[1] / denom
}

# Cramér's V：基于未校正的 Pearson χ²（2×2 不套 Yates 校正）
.stats_cramers_v <- function(tab) {
  chi <- tryCatch(suppressWarnings(stats::chisq.test(tab, correct = FALSE)),
                  error = function(e) NULL)
  if (is.null(chi)) return(NA_real_)
  n <- sum(tab)
  if (n == 0) return(NA_real_)
  r <- nrow(tab); k <- ncol(tab)
  denom <- n * (min(r, k) - 1)
  if (!is.finite(denom) || denom <= 0) return(NA_real_)
  v <- sqrt(as.numeric(chi$statistic) / denom)
  if (!length(v) || !is.finite(v[1])) NA_real_ else as.numeric(v[1])
}

## ---- 结果组装 ---------------------------------------------------------------
# 保证 JSON 字段是标量：numeric(0)/NULL 一律落成 NA，避免序列化成 []
.stats_num1 <- function(x, default = NA_real_) {
  if (is.null(x) || !length(x)) return(default)
  v <- suppressWarnings(as.numeric(x[[1]]))
  if (!length(v) || is.na(v)) default else v
}

.stats_result <- function(method, stat = NA_real_, df = NA_real_, p = NA_real_,
                          estimate = NA_real_, estimate_name = "", n = NA_integer_,
                          groups = character(0), notes = character(0), code = character(0),
                          extra = list(), vars = character(0), pairs = list()) {
  list(
    method = method$id %||% "",
    methodLabel = method$label %||% "",
    statistic = .stats_num1(stat),
    df = .stats_num1(df),
    p = .stats_num1(p),
    estimate = .stats_num1(estimate),
    estimateName = estimate_name,
    n = as.integer(.stats_num1(n)),
    groups = as.list(groups),
    # vars 顺序约定：[被比较的数值/分类变量, 分组变量或第二个数值变量]
    # 前端「图表建议」依赖它来还原 x/y，不能省略
    vars = as.list(vars),
    notes = as.list(notes),
    code = paste(code, collapse = "\n"),
    pairs = pairs,
    extra = extra
  )
}

# 多组两两比较的 p 值（供图上标注按对取值）
# 默认用 Holm 校正控制族错误率；返回的 p 已经是校正后的值。
.stats_pairwise <- function(x, g, method = c("t", "wilcox")) {
  method <- match.arg(method)
  tab <- tryCatch({
    if (identical(method, "t")) {
      stats::pairwise.t.test(x, g, p.adjust.method = "holm", pool.sd = FALSE)$p.value
    } else {
      suppressWarnings(stats::pairwise.wilcox.test(x, g, p.adjust.method = "holm"))$p.value
    }
  }, error = function(e) NULL)
  if (is.null(tab)) return(list())
  out <- list()
  for (i in seq_len(nrow(tab))) {
    for (j in seq_len(ncol(tab))) {
      pv <- tab[i, j]
      if (!is.na(pv)) out[[length(out) + 1L]] <- list(group1 = rownames(tab)[i],
                                                       group2 = colnames(tab)[j],
                                                       p = as.numeric(pv))
    }
  }
  out
}

# 小样本 r×c 列联表的 Monte Carlo 卡方 p 值。
# 用固定种子保证结果可复现；计算后恢复全局 RNG 状态，不污染调用方。
.stats_chisq_sim_seed <- 20261218L
.stats_chisq_sim_B <- 10000L
.stats_sim_chisq <- function(tab, B = .stats_chisq_sim_B,
                             seed = .stats_chisq_sim_seed) {
  had_seed <- exists(".Random.seed", envir = .GlobalEnv, inherits = FALSE)
  if (had_seed) old_seed <- get(".Random.seed", envir = .GlobalEnv, inherits = FALSE)
  on.exit({
    if (had_seed) {
      assign(".Random.seed", old_seed, envir = .GlobalEnv)
    } else if (exists(".Random.seed", envir = .GlobalEnv, inherits = FALSE)) {
      rm(".Random.seed", envir = .GlobalEnv)
    }
  }, add = TRUE)
  set.seed(seed)
  ct <- suppressWarnings(stats::chisq.test(tab, simulate.p.value = TRUE, B = B))
  list(statistic = .stats_num1(ct$statistic), df = .stats_num1(ct$parameter),
       p = .stats_num1(ct$p.value))
}

## ---- 主入口 -----------------------------------------------------------------
# 参数：
#   y       : 数值列名（因变量）
#   group   : 分组列名（可为空 → 相关分析）
#   x       : 第二数值列名（相关分析时使用）
#   method  : 指定检验 id；空表示自动推荐
#   data    : 数据框（已加工）
.ggspec_stats_test <- function(d, y = "", x = "", group = "", method = "") {
  if (is.null(d) || !nrow(d)) stop("没有可用数据")
  d <- as.data.frame(d)
  d <- d[, setdiff(names(d), ".gg_rid"), drop = FALSE]
  n_total <- nrow(d)

  y <- as.character(y %||% "")
  x <- as.character(x %||% "")
  group <- as.character(group %||% "")
  method <- as.character(method %||% "")
  if (nzchar(group) && nzchar(y) && identical(y, group)) {
    stop("数值变量与分组变量不能是同一列，请选择不同的变量")
  }
  if (!nzchar(group) && nzchar(x) && nzchar(y) && identical(x, y)) {
    stop("相关分析的两个变量不能是同一列")
  }

  is_num <- function(v) v %in% names(d) && .stats_is_numeric(d[[v]])
  is_grp <- function(v) v %in% names(d) && .stats_is_groupable(d[[v]])

  # ---- 相关分析：y + x，无分组 ----
  if (!nzchar(group) && nzchar(x) && is_num(y) && is_num(x)) {
    ok <- stats::complete.cases(d[[y]], d[[x]])
    dy <- d[[y]][ok]; dx <- d[[x]][ok]
    if (length(dy) < 3) stop("有效样本不足（< 3 行）")
    # 未指定方法时默认 Pearson；显式指定 spearman 时保留
    id <- if (nzchar(method)) method else "cor.test"
    if (identical(id, "cor.test.spearman")) {
      ct <- suppressWarnings(stats::cor.test(dx, dy, method = "spearman"))
      est_name <- "rho"
      # Spearman 的 $statistic 是 S（秩统计量），rho 在 $estimate 里
      stat_val <- as.numeric(ct$estimate)
      # cor.test 的 Spearman 分支不提供 parameter；显式使用 NA 而不是 numeric(0)
      df_val <- NA_real_
    } else {
      ct <- stats::cor.test(dx, dy, method = "pearson")
      est_name <- "r"
      stat_val <- as.numeric(ct$statistic)
      df_val <- as.numeric(ct$parameter)
    }
    norm <- .stats_check_normality(dy)
    notes <- c(norm$note)
    if (identical(id, "cor.test") && identical(norm$ok, FALSE)) {
      notes <- c(notes, "提示：因变量偏离正态，可考虑 Spearman（cor.test.spearman）")
    }
    return(.stats_result(
      .stats_method_by_id(id) %||% list(id = id, label = "相关分析"),
      stat = stat_val, df = df_val, p = ct$p.value,
      estimate = as.numeric(ct$estimate), estimate_name = est_name, n = length(dy),
      groups = c(y, x), notes = notes, vars = c(y, x),
      code = c("# 相关分析",
               if (identical(est_name, "rho"))
                 sprintf("stats::cor.test(df$%s, df$%s, method = \"spearman\")", y, x)
               else sprintf("stats::cor.test(df$%s, df$%s, method = \"pearson\")", y, x))
    ))
  }

  # ---- 配对 t 检验：必须在丢弃 y 缺失前按原行序配对 ----
  # 分组缺失的行不参与；两水平观测数不等直接报错（不截断）；
  # 第 k 个观测配成一对，任一侧 y 缺失则该对整对删除。
  if (nzchar(group) && is_num(y) && is_grp(group) &&
      identical(method, "t.test.paired")) {
    m <- .stats_method_by_id("t.test.paired")
    g_keep <- !is.na(d[[group]])
    lv_raw <- unique(as.character(d[[group]][g_keep]))
    if (length(lv_raw) != 2) stop("配对 t 检验要求恰好 2 组")
    raw_y <- d[[y]][g_keep]
    raw_g <- as.character(d[[group]])[g_keep]
    a_raw <- raw_y[raw_g == lv_raw[1]]
    b_raw <- raw_y[raw_g == lv_raw[2]]
    if (length(a_raw) != length(b_raw)) {
      stop(sprintf("配对 t 检验要求两个水平的观测数一致（%s: %d，%s: %d），无法逐位置配对；请检查行序或改用独立样本检验",
                   lv_raw[1], length(a_raw), lv_raw[2], length(b_raw)))
    }
    ps <- .stats_paired_series(a_raw, b_raw)
    k <- ps$k
    diff <- ps$diff
    sdd <- stats::sd(diff)
    # 配对差值若是常量，t 检验无定义，给出明确提示
    if (!is.finite(sdd) || sdd == 0) {
      stop(sprintf("配对差值恒为常数（%d 对），配对 t 检验无定义；请检查分组是否为同一样本的重复测量",
                   k))
    }
    tt <- stats::t.test(ps$a, ps$b, paired = TRUE)
    d_z <- mean(diff) / sdd
    norm_d <- .stats_check_normality(diff)
    notes <- c(
      norm_d$note,
      sprintf("按原行序逐位置配对：%d 对完整观测（每水平 n=%d，总 n=%d）", k, k, 2L * k),
      if (ps$n_incomplete > 0)
        sprintf("任一侧缺失的不完整对整对删除：%d 对", ps$n_incomplete),
      "配对 t 检验对差值做正态性检查（Shapiro-Wilk），不做方差齐性检验"
    )
    return(.stats_result(
      m, stat = as.numeric(tt$statistic), df = as.numeric(tt$parameter),
      p = tt$p.value, estimate = d_z, estimate_name = "Cohen's d_z",
      n = 2L * k,
      groups = c(sprintf("%s (n=%d)", lv_raw[1], k),
                 sprintf("%s (n=%d)", lv_raw[2], k)),
      notes = notes, vars = c(y, group),
      extra = list(k = k, n_incomplete = ps$n_incomplete,
                   difference = "second - first"),
      code = c("# 配对 t 检验（按原行序逐位置配对；不完整对整对删除）",
               sprintf("pair_g <- as.character(df$%s)", group),
               sprintf("pair1 <- df$%s[!is.na(pair_g) & pair_g == %s]", y, r_string(lv_raw[1])),
               sprintf("pair2 <- df$%s[!is.na(pair_g) & pair_g == %s]", y, r_string(lv_raw[2])),
               "stopifnot(length(pair1) == length(pair2))",
               "ok <- !is.na(pair1) & !is.na(pair2)",
               "t.test(pair1[ok], pair2[ok], paired = TRUE)")
    ))
  }

  # ---- 均值比较：y + group ----
  if (nzchar(group) && is_num(y) && is_grp(group)) {
    ok <- !is.na(d[[y]]) & !is.na(d[[group]])
    dy <- d[[y]][ok]; dg <- as.character(d[[group]][ok])
    lv <- unique(dg)
    if (length(lv) < 2) stop("分组变量至少需要 2 个有效水平")
    groups_list <- lapply(lv, function(g) dy[dg == g])
    names(groups_list) <- lv

    # 只有 2 组时，取前两组做两样本检验（3 组以上用整体检验）
    id <- method
    if (!nzchar(id)) id <- if (length(lv) == 2) "t.test" else "aov"
    m <- .stats_method_by_id(id)
    if (is.null(m)) stop(sprintf("未知检验方法: %s", id))

    if (identical(id, "t.test")) {
      if (length(lv) != 2) stop("两样本 t 检验要求恰好 2 组")
      a <- groups_list[[1]]; b <- groups_list[[2]]
      if (length(a) < 2 || length(b) < 2) stop("每组的有效样本不足（< 2）")
      tt <- stats::t.test(a, b)
      norm_a <- .stats_check_normality(a)
      norm_b <- .stats_check_normality(b)
      var_chk <- .stats_check_variance(list(a, b))
      notes <- c(norm_a$note, norm_b$note, var_chk$note)
      if (identical(norm_a$ok, FALSE) || identical(norm_b$ok, FALSE)) {
        notes <- c(notes, "提示：有组偏离正态，可考虑 Mann-Whitney（wilcox.test）")
      }
      if (identical(var_chk$ok, FALSE)) {
        notes <- c(notes, "提示：方差不齐，已默认使用 Welch t 检验（R 的 t.test 默认）")
      }
      return(.stats_result(
        m, stat = as.numeric(tt$statistic), df = as.numeric(tt$parameter),
        p = tt$p.value,
        estimate = .stats_cohen_d(a, b), estimate_name = "Cohen's d",
        n = length(a) + length(b),
        groups = c(sprintf("%s (n=%d)", lv[1], length(a)),
                   sprintf("%s (n=%d)", lv[2], length(b))),
        notes = notes, vars = c(y, group),
        code = c("# 两样本均值比较",
                 sprintf("t.test(df$%s[df$%s == %s], df$%s[df$%s == %s])",
                         y, group, r_string(lv[1]), y, group, r_string(lv[2])))
      ))
    }

    if (identical(id, "wilcox.test")) {
      if (length(lv) != 2) stop("Mann-Whitney 检验要求恰好 2 组")
      a <- groups_list[[1]]; b <- groups_list[[2]]
      wt <- suppressWarnings(stats::wilcox.test(a, b))
      return(.stats_result(
        m, stat = as.numeric(wt$statistic), df = NA_real_, p = wt$p.value,
        estimate = NA_real_, estimate_name = "",
        n = length(a) + length(b),
        groups = c(sprintf("%s (n=%d)", lv[1], length(a)),
                   sprintf("%s (n=%d)", lv[2], length(b))),
        vars = c(y, group),
        notes = c("非参数检验，比较分布位置（中位数）"),
        code = c("# 两样本位置比较（非参数）",
                 sprintf("wilcox.test(df$%s[df$%s == %s], df$%s[df$%s == %s])",
                         y, group, r_string(lv[1]), y, group, r_string(lv[2])))
      ))
    }

    if (identical(id, "aov") || identical(id, "kruskal.test")) {
      if (length(lv) < 2) stop("方差分析至少需要 2 组")
      if (identical(id, "aov")) {
        fit <- stats::aov(dy ~ factor(dg))
        at <- summary(fit)[[1]]
        eta <- .stats_eta2(fit)
        notes <- c(.stats_check_variance(groups_list)$note)
        notes <- c(notes, "两两比较 p 值已用 Holm 法做多重比较校正")
        # 各组正态性简查（组数过多时只看前 5 组，避免刷屏）
        for (g in head(lv, 5)) {
          nc <- .stats_check_normality(groups_list[[g]])
          notes <- c(notes, sprintf("组 %s: %s", g, nc$note))
        }
        return(.stats_result(
          m, stat = at[["F value"]][1], df = at[["Df"]][1],
          p = at[["Pr(>F)"]][1], estimate = eta, estimate_name = "eta²",
          n = sum(vapply(groups_list, length, integer(1))),
          groups = sprintf("%s (n=%d)", lv, vapply(groups_list, length, integer(1))),
          notes = notes, vars = c(y, group),
          pairs = .stats_pairwise(dy, factor(dg), "t"),
          code = c("# 单因素方差分析",
                   sprintf("fit <- aov(%s ~ %s, data = df)", y, group),
                   "summary(fit)")
        ))
      }
      kt <- stats::kruskal.test(dy, factor(dg))
      return(.stats_result(
        m, stat = as.numeric(kt$statistic), df = as.numeric(kt$parameter), p = kt$p.value,
        estimate = NA_real_, estimate_name = "",
        n = length(dy),
        groups = sprintf("%s (n=%d)", lv, vapply(groups_list, length, integer(1))),
        vars = c(y, group),
        pairs = .stats_pairwise(dy, factor(dg), "wilcox"),
        notes = c("非参数检验，比较各组分布位置",
                  "两两比较 p 值已用 Holm 法做多重比较校正"),
        code = c("# Kruskal-Wallis 检验",
                 sprintf("kruskal.test(%s ~ %s, data = df)", y, group))
      ))
    }

    stop(sprintf("方法 %s 不适用于「数值 + 分组」组合", id))
  }

  # ---- 分类关联：y + group，两者都是分类 ----
  if (nzchar(group) && !is_num(y) && is_grp(group) && y %in% names(d)) {
    ok <- !is.na(d[[y]]) & !is.na(d[[group]])
    tab <- table(as.character(d[[y]][ok]), as.character(d[[group]][ok]))
    if (nrow(tab) < 2 || ncol(tab) < 2) stop("两个分类变量都至少需要 2 个水平")
    id <- if (nzchar(method)) method else "chisq.test"
    m <- .stats_method_by_id(id)
    if (is.null(m)) stop(sprintf("未知检验方法: %s", id))
    if (identical(id, "fisher.test")) {
      ft <- tryCatch(stats::fisher.test(tab), error = function(e) e)
      if (inherits(ft, "error")) stop(sprintf("Fisher 精确检验失败: %s", conditionMessage(ft)))
      ft_est <- suppressWarnings(as.numeric(ft$estimate))
      has_or <- length(ft_est) == 1 && is.finite(ft_est[1])
      fisher_notes <- c("Fisher 精确检验适用于小样本/稀疏列联表")
      if (!has_or) fisher_notes <- c(fisher_notes, "r×c 列联表没有单一优势比，estimate 记为 NA")
      return(.stats_result(
        m, stat = NA_real_, df = NA_real_, p = ft$p.value,
        estimate = if (has_or) ft_est[1] else NA_real_,
        estimate_name = "odds ratio",
        n = sum(tab), groups = c(y, group), vars = c(y, group),
        notes = fisher_notes,
        extra = list(pMethod = "fisher.test", oddsRatio = has_or),
        code = c("# Fisher 精确检验",
                 sprintf("fisher.test(table(df$%s, df$%s))", y, group))
      ))
    }
    if (!identical(id, "chisq.test")) {
      stop(sprintf("方法 %s 不适用于「分类 + 分类」组合", id))
    }
    # 默认推断：期望频数全部 >= 5 时用 Pearson 卡方；
    # 2×2 且期望频数 < 5 时改用 Fisher 精确检验；
    # 更大列联表期望频数偏小时改用 Monte Carlo 模拟卡方 p 值。
    ct <- suppressWarnings(stats::chisq.test(tab))
    expected <- ct$expected
    warn <- any(expected < 5)
    small_pct <- 100 * mean(expected < 5)
    min_expected <- min(expected)
    ct_unc <- suppressWarnings(stats::chisq.test(tab, correct = FALSE))
    v_est <- .stats_cramers_v(tab)
    p_method <- "chisq.test"
    stat_val <- as.numeric(ct$statistic)
    df_val <- as.numeric(ct$parameter)
    p_val <- ct$p.value
    notes <- c(sprintf("期望频数 < 5 的格子占比 %.0f%%（最小期望频数 %.2f）",
                       small_pct, min_expected))
    warn_txt <- ""
    code <- c("# 卡方独立性检验",
              sprintf("chisq.test(table(df$%s, df$%s))", y, group))
    if (warn) {
      is_2x2 <- identical(dim(tab), c(2L, 2L))
      p_method <- if (is_2x2) "fisher.test" else "simulated.chisq"
      if (is_2x2) {
        ft <- tryCatch(stats::fisher.test(tab), error = function(e) e)
        if (!inherits(ft, "error")) {
          p_val <- .stats_num1(ft$p.value)
          stat_val <- .stats_num1(ct_unc$statistic)
          df_val <- .stats_num1(ct_unc$parameter)
          warn_txt <- "期望频数 < 5：p 值已改用 Fisher 精确检验"
          notes <- c(notes, sprintf("提示：%s（fisher.test）；统计量为未校正 Pearson χ²", warn_txt))
          code <- c("# 卡方独立性检验（期望频数 < 5：p 值采用 Fisher 精确检验）",
                    sprintf("tab <- table(df$%s, df$%s)", y, group),
                    "fisher.test(tab)")
        } else {
          p_method <- "simulated.chisq"
        }
      }
      if (identical(p_method, "simulated.chisq")) {
        sim <- .stats_sim_chisq(tab)
        stat_val <- sim$statistic
        df_val <- sim$df
        p_val <- sim$p
        warn_txt <- sprintf("期望频数 < 5：p 值已改用 Monte Carlo 模拟卡方检验（B = %d）",
                            .stats_chisq_sim_B)
        notes <- c(notes, sprintf("提示：%s（固定种子 %d）；统计量为未校正 Pearson χ²",
                                  warn_txt, .stats_chisq_sim_seed))
        code <- c("# 卡方独立性检验（期望频数 < 5：p 值采用 Monte Carlo 模拟）",
                  sprintf("tab <- table(df$%s, df$%s)", y, group),
                  sprintf("set.seed(%dL)", .stats_chisq_sim_seed),
                  sprintf("suppressWarnings(chisq.test(tab, simulate.p.value = TRUE, B = %d))",
                          .stats_chisq_sim_B))
      }
    } else {
      notes <- c(notes, "期望频数均 ≥ 5，p 值来自 Pearson 卡方检验")
    }
    res <- .stats_result(
      m, stat = stat_val, df = df_val, p = p_val,
      estimate = v_est, estimate_name = "Cramér's V",
      n = sum(tab), groups = c(y, group), notes = notes, vars = c(y, group),
      extra = list(expected = expected, minExpected = min_expected,
                   smallExpected = warn, pMethod = p_method,
                   warning = warn_txt,
                   statisticMethod = if (warn) "pearson.uncorrected" else "chisq.test.default"),
      code = code
    )
    # 同时提供顶层字段，便于只读取轻量 result 的 UI / API 消费方展示警告与方法
    res$pMethod <- p_method
    res$expected <- expected
    res$warnings <- as.list(if (nzchar(warn_txt)) warn_txt else character(0))
    return(res)
  }

  stop("变量组合不受支持：请选择「数值 + 分组」、「分类 + 分类」或「数值 + 数值（相关）」")
}

## ---- 自动推荐 ---------------------------------------------------------------
# 依据当前数据的列角色，推荐一组可用检验
.ggspec_stats_suggest <- function(d) {
  if (is.null(d)) return(list(methods = list(), roles = list()))
  d <- as.data.frame(d)
  nm <- setdiff(names(d), ".gg_rid")
  num <- nm[vapply(nm, function(v) .stats_is_numeric(d[[v]]), logical(1))]
  grp <- nm[vapply(nm, function(v) .stats_is_groupable(d[[v]]), logical(1))]
  grp_not_num <- setdiff(grp, num)
  methods <- list()
  if (length(num) && length(grp)) {
    has_two_level_grp <- any(vapply(grp, function(v) {
      length(unique(as.character(d[[v]][!is.na(d[[v]])]))) == 2L
    }, logical(1)))
    methods <- c(methods, list(.stats_method_by_id("t.test"),
                               .stats_method_by_id("wilcox.test"),
                               if (has_two_level_grp) .stats_method_by_id("t.test.paired"),
                               .stats_method_by_id("aov"),
                               .stats_method_by_id("kruskal.test")))
  }
  if (length(grp_not_num) >= 2) {
    methods <- c(methods, list(.stats_method_by_id("chisq.test"),
                               .stats_method_by_id("fisher.test")))
  }
  if (length(num) >= 2) {
    methods <- c(methods, list(.stats_method_by_id("cor.test"),
                               .stats_method_by_id("cor.test.spearman")))
  }
  list(methods = methods[!vapply(methods, is.null, logical(1))],
       roles = list(numeric = as.list(num), groupable = as.list(grp),
                    categorical = as.list(grp_not_num)))
}
