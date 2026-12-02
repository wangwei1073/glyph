# =============================================================================
# Glyph → MedSuite 结果契约（ResultSchema v1）适配层
#
# 契约正文：medstat/docs/结果契约-ResultSchema.md
# 机器可读：medstat/docs/result.schema.json
#
# Glyph 的产出形态与其他三个工具不同：
#   - 统计/Meta/预测模型以**表格**为主，图是附属；
#   - Glyph 以**图**为主，表格通常为空，代码（可复现）才是核心资产。
# 因此契约里 claims：tables 可为空数组，figures 必须有，extras$code 存 R 代码。
#
# 与 Python / Node 侧同一条硬规则：单元格一律格式化成字符串，无值写 "—"。
# =============================================================================

GG_CONTRACT_SCHEMA <- "medsuite.result/1"

# ---- 格式化 ----------------------------------------------------------------

.gg_num <- function(x, digits = 2) {
  if (is.null(x) || length(x) == 0) return("—")
  v <- suppressWarnings(as.numeric(x[1]))
  if (is.na(v)) return("—")
  formatC(v, format = "f", digits = digits)
}

# ---- 主转换 ----------------------------------------------------------------

#' 把一次绘图产出转成契约 Result
#'
#' @param title     图标题（用户起的名字，或按图形类型生成）
#' @param files     图片路径（相对 /files 的 URL 或文件名），至少一个
#' @param code      生成该图的 R 代码（可复现锚点）
#' @param spec      绘图规格（list），写入 extras 供溯源
#' @param snap      数据集快照 id（Glyph 有 /api/data/snapshot）
#' @param geoms     图形要素（如 c("point","line")），用于方法标识与摘要
#' @param notes     额外说明
#' @return 符合 MedSuite ResultSchema v1 的 list
gg_contract_result <- function(title, files, code = "", spec = NULL,
                               snap = NULL, geoms = character(0),
                               notes = character(0)) {
  files <- as.character(files %||% character(0))
  files <- files[nzchar(files)]
  if (!length(files)) stop("gg_contract_result: 至少需要一张图")

  geoms <- as.character(geoms %||% character(0))
  method <- if (length(geoms)) paste0("plot_", geoms[1]) else "plot"

  title <- as.character(title %||% "")[1]
  if (!nzchar(title)) title <- "自定义图形"

  tabs <- .gg_spec_table(spec)
  tabs <- Filter(Negate(is.null), list(tabs))

  out_notes <- as.character(notes %||% character(0))
  out_notes <- c(out_notes,
                 sprintf("图形由 Glyph（ggplot2）生成，包含 %d 个图形要素%s。",
                         length(geoms),
                         if (length(geoms)) paste0("：", paste(geoms, collapse = "、")) else ""),
                 "该图附带可复现的 R 代码，见 extras.code；换机器执行同一份代码应得到相同图形（字体环境除外）。")

  list(
    schema = GG_CONTRACT_SCHEMA,
    tool = "glyph",
    method = method,
    title = title,
    n = NULL,
    snap = (snap %||% NULL),
    snap_hash = NULL,
    premise = list(),
    rows = list(),
    # 契约允许 tables 为空数组：绘图没有"统计表"可出
    tables = tabs,
    # 用 list 而不是 character 向量：jsonlite 的 auto_unbox 会把长度 1 的
    # 原子向量降成标量，figures 只有一张时就变成 "a.png" 而非 ["a.png"]，
    # 消费方（Python/JS）会把它当字符串长度处理。契约要求恒为数组。
    figures = as.list(files),
    notes = as.list(out_notes),
    extras = list(
      geoms = geoms,
      code = as.character(code %||% "")[1],
      spec = spec,
      # 该结果没有键值摘要，渲染层据此跳过"关键数值"区块
      rows_redundant = TRUE
    ),
    ts = format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  )
}

#' 从绘图规格里抽一张"图形要素"小表（可选）
#' spec 结构宽松，抽不到就返回 NULL（契约允许没有表）
.gg_spec_table <- function(spec) {
  if (is.null(spec) || !is.list(spec)) return(NULL)

  rows <- list()
  push <- function(k, v) {
    v <- as.character(v %||% "")[1]
    if (nzchar(v)) rows[[length(rows) + 1]] <<- list(k, v)
  }

  push("图形类型", spec$geom %||% (if (length(spec$layers)) "多图层" else NULL))
  push("X 轴", spec$x %||% spec$xvar)
  push("Y 轴", spec$y %||% spec$yvar)
  push("分组", spec$color %||% spec$fill %||% spec$group)
  push("数据集", spec$dataset %||% spec$data)

  if (!length(rows)) return(NULL)
  list(
    caption = "表 1　图形要素",
    columns = c("项目", "设置"),
    rows = lapply(rows, function(r) unname(unlist(r, use.names = FALSE)))
  )
}

# ---- 轻量校验（与 medstat / meta-master / clinmodel 同一套规则）--------------

gg_contract_validate <- function(result, strict = TRUE) {
  probs <- character(0)
  if (!is.list(result)) return("FATAL: 结果不是对象")
  if (is.null(result$method) || !nzchar(as.character(result$method)))
    probs <- c(probs, "FATAL: 缺少 method")
  if (is.null(result$title) || !nzchar(as.character(result$title)))
    probs <- c(probs, "FATAL: 缺少 title")

  tabs <- result$tables %||% list()
  if (!is.list(tabs)) probs <- c(probs, "FATAL: tables 应为数组")
  for (ti in seq_along(tabs)) {
    tb <- tabs[[ti]]
    tag <- sprintf("表 %d", ti)
    cols <- tb$columns
    if (is.null(cols) || length(cols) == 0) {
      probs <- c(probs, sprintf("FATAL: %s 缺少 columns", tag)); next
    }
    if (!is.character(cols))
      probs <- c(probs, sprintf("FATAL: %s 的 columns 必须全是字符串", tag))
    rows <- tb$rows %||% list()
    for (ri in seq_along(rows)) {
      row <- rows[[ri]]
      if (length(row) != length(cols))
        probs <- c(probs, sprintf("FATAL: %s 第 %d 行有 %d 列，表头 %d 列",
                                  tag, ri, length(row), length(cols)))
      if (strict && any(vapply(row, is.numeric, logical(1))))
        probs <- c(probs, sprintf("WARN: %s 第 %d 行含数字类型", tag, ri))
    }
  }

  # Glyph 特有：必须有图
  figs <- result$figures %||% character(0)
  if (!length(figs)) probs <- c(probs, "FATAL: 图形工作台的结果必须含至少一张图")

  probs
}

gg_contract_conforming <- function(result) {
  !any(grepl("^FATAL:", gg_contract_validate(result, strict = FALSE)))
}
