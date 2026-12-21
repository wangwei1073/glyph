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
#
# 说明：Glyph 当前没有持久化的数据快照库，/api/data/snapshot 只导出 CSV，
# 不产生快照 id 或内容哈希。因此 snap 仅作为可选的外部标识原样透传，
# 默认 NULL；snap_hash 无真实来源，保持 NULL（契约允许两者为 null）。
# =============================================================================

GG_CONTRACT_SCHEMA <- "medsuite.result/1"

# ---- 内部辅助：严格标量 / 数组 / 文本提取 ------------------------------------

.gg_is_scalar_chr <- function(x, allow_empty = FALSE) {
  is.character(x) && length(x) == 1L && !is.na(x) &&
    (allow_empty || nzchar(trimws(x)))
}

# R 侧对 JSON 数组的两种表示都要识别：
#   - fromJSON(simplifyVector = FALSE) / list(...)：仅**无名** list（含 list()）是数组；
#     带 names 的 list（哪怕名字全空或 NA）在 jsonlite 下会序列化成 JSON 对象而非数组。
#   - R 原子向量：长度 1 在 jsonlite auto_unbox 下是标量，长度 != 1 是数组；
#     jsonlite 会忽略原子向量的 names，所以具名原子向量长度 >1 仍是数组。
#   - 矩阵/数组（带 dim）不是可平铺的 JSON 字符串数组：它们会序列化成嵌套数组，
#     不能作为 figures/notes/columns/rows/geoms 等一维数组放行。
.gg_is_array <- function(x) {
  if (is.null(x)) return(FALSE)
  if (is.list(x)) return(is.null(names(x)))
  is.atomic(x) && is.null(dim(x)) && length(x) != 1L
}

.gg_string_array <- function(x, min_len = 0L, non_empty = TRUE) {
  if (!.gg_is_array(x) || length(x) < min_len) return(FALSE)
  ok <- vapply(seq_along(x), function(i) {
    el <- x[[i]]
    is.character(el) && length(el) == 1L && !is.na(el) &&
      (!non_empty || nzchar(trimws(el)))
  }, logical(1))
  all(ok)
}

.gg_first_text <- function(x) {
  if (is.null(x)) return(NULL)
  s <- tryCatch(as.character(x), error = function(e) character(0))
  if (!length(s)) return(NULL)
  s <- s[!is.na(s) & nzchar(trimws(s))]
  if (!length(s)) return(NULL)
  s[[1L]]
}

.gg_first_text_any <- function(xs) {
  for (x in xs) {
    s <- .gg_first_text(x)
    if (!is.null(s)) return(s)
  }
  NULL
}

.gg_text_values <- function(x) {
  if (is.null(x)) return(character(0))
  s <- tryCatch(as.character(x), error = function(e) character(0))
  unique(s[!is.na(s) & nzchar(trimws(s))])
}

# 精确取字段：不用 $，避免 list 的部分匹配（如 $map 命中 mapper）
.gg_has_field <- function(x, key) {
  is.list(x) && !is.null(names(x)) && key %in% names(x)
}

.gg_field <- function(x, key) {
  if (!.gg_has_field(x, key)) return(NULL)
  x[[key]]
}

# ---- 主转换 ----------------------------------------------------------------

#' 把一次绘图产出转成契约 Result
#'
#' @param title     图标题（用户起的名字，或按图形类型生成）；NA/空/零长度回落默认名
#' @param files     图片路径（相对 /files 的 URL 或文件名），至少一个；NA/空值会被过滤
#' @param code      生成该图的 R 代码（可复现锚点）；NA 归一化为空串
#' @param spec      绘图规格（list），写入 extras 供溯源
#' @param snap      可选的数据快照标识（字符串或 NULL）。Glyph 目前没有持久化
#'                  快照库，/api/data/snapshot 只导出 CSV，不会返回快照 id；调用方
#'                  可传外部标识原样记录，无则保持 NULL。
#' @param geoms     图形要素（如 c("point","line")），用于方法标识与摘要
#' @param notes     额外说明；NA/空值会被过滤
#' @param pin_store 可选图库存储（如 state$pin_store）。给定时拼图（patchwork）规格按
#'                  slot$pin 解析保存的 specJson：汇总子图 geoms/X/Y/分组/数据集，
#'                  code pin 标为代码图槽位，缺失/损坏/循环引用标为未知槽位；
#'                  geoms 未显式传入时用解析出的子图 geoms 填 method/notes/extras.geoms
#' @param state     可选运行时 state；未传 pin_store 时取其 state$pin_store
#' @return 符合 MedSuite ResultSchema v1 的 list；所有数组字段保持 JSON 数组
gg_contract_result <- function(title, files, code = "", spec = NULL,
                               snap = NULL, geoms = character(0),
                               notes = character(0),
                               pin_store = NULL, state = NULL) {
  ps <- .gg_contract_pin_store(pin_store, state)
  files <- .gg_text_values(files)
  if (!length(files)) stop("gg_contract_result: 至少需要一张图")

  geoms_in <- .gg_text_values(geoms)
  # 拼图规格没有顶层 layers，geoms 可由槽位解析结果补齐（显式传入的 geoms 优先）
  pw_info <- .gg_spec_patchwork_info_for(spec, ps)
  geoms <- if (length(geoms_in)) geoms_in else if (!is.null(pw_info)) pw_info$geoms else character(0)
  method <- if (length(geoms)) paste0("plot_", geoms[[1L]]) else "plot"

  title_txt <- .gg_first_text(title)
  if (is.null(title_txt)) title_txt <- "自定义图形"

  tabs <- .gg_spec_table(spec, pin_store = ps)
  tabs <- Filter(Negate(is.null), list(tabs))

  out_notes <- .gg_text_values(notes)
  out_notes <- c(out_notes,
                 sprintf("图形由 Glyph（ggplot2）生成，包含 %d 个图形要素%s。",
                         length(geoms),
                         if (length(geoms)) paste0("：", paste(geoms, collapse = "、")) else ""),
                 "该图附带可复现的 R 代码，见 extras.code；换机器执行同一份代码应得到相同图形（字体环境除外）。")
  if (!is.null(pw_info)) {
    bits <- character(0)
    if (length(pw_info$code))
      bits <- c(bits, sprintf("代码图槽位 %d 个（%s，未展开图层）", length(pw_info$code),
                              paste(pw_info$code, collapse = "、")))
    if (length(pw_info$missing))
      bits <- c(bits, sprintf("未知/无法解析槽位 %d 个（%s）", length(pw_info$missing),
                              paste(pw_info$missing, collapse = "、")))
    if (length(bits)) out_notes <- c(out_notes, paste0("拼图摘要提示：", paste(bits, collapse = "；"), "。"))
  }

  code_txt <- .gg_first_text(code)
  if (is.null(code_txt)) code_txt <- ""

  snap_val <- .gg_first_text(snap)

  # 空 spec 若是无名 list()，jsonlite 会序列化成 []；转成具名空 list 输出 {}。
  spec_val <- spec
  if (is.list(spec_val) && length(spec_val) == 0L && is.null(names(spec_val))) {
    spec_val <- structure(list(), names = character(0))
  }

  list(
    schema = GG_CONTRACT_SCHEMA,
    tool = "glyph",
    method = method,
    title = title_txt,
    n = NULL,
    snap = snap_val,
    snap_hash = NULL,
    premise = list(),
    rows = list(),
    # 契约允许 tables 为空数组：绘图没有"统计表"可出
    tables = tabs,
    # 用 list 而不是 character 向量：jsonlite 的 auto_unbox 会把长度 1 的
    # 原子向量降成标量。契约要求这些字段恒为 JSON 数组，故一律 as.list()。
    figures = as.list(files),
    notes = as.list(out_notes),
    extras = list(
      geoms = as.list(geoms),
      code = code_txt,
      spec = spec_val,
      # 该结果没有键值摘要，渲染层据此跳过"关键数值"区块
      rows_redundant = TRUE
    ),
    ts = format(Sys.time(), "%Y-%m-%d %H:%M:%S")
  )
}

# ---- 规格摘要表 -------------------------------------------------------------

# 取 aes 项对应的文本：兼容 {map}/{expr}/{value} 包装与裸值；
# 精确按 [[ ]] 取名，避免 map 部分匹配到 mapper。
.gg_aes_value_text <- function(v) {
  if (is.null(v)) return(NULL)
  if (is.list(v)) {
    for (k in c("map", "expr", "value")) {
      if (!(k %in% names(v))) next
      s <- .gg_first_text(v[[k]])
      if (!is.null(s)) return(s)
    }
    return(NULL)
  }
  .gg_first_text(v)
}

.gg_aes_values <- function(aes, keys) {
  if (!is.list(aes)) return(character(0))
  out <- character(0)
  for (k in keys) {
    if (!(k %in% names(aes))) next
    s <- .gg_aes_value_text(aes[[k]])
    if (!is.null(s) && !(s %in% out)) out <- c(out, s)
  }
  out
}

# ---- 拼图槽位解析 -----------------------------------------------------------
# 产品前端的拼图槽位只保存 {pin, op}（见 PinPanel.vue）；子图规格由 pin_store 按 pin id
# 提供。契约转换因此可选接收 pin_store（或 state，从中取 state$pin_store）：
#   - spec pin：解析保存的 specJson 并递归汇总所有可见层；
#   - code pin：图层无法静态展开，只能标注为代码图槽位，不计入 geoms；
#   - 缺失/无规格/JSON 损坏/循环引用：标为未知槽位，不假装摘要完整。

.gg_contract_pin_store <- function(pin_store = NULL, state = NULL) {
  if (!is.null(pin_store)) return(pin_store)
  if (is.null(state)) return(NULL)
  tryCatch({
    if (is.environment(state) || is.list(state)) state[["pin_store"]] else NULL
  }, error = function(e) NULL)
}

.gg_empty_spec_info <- function() {
  list(geoms = character(0), xs = character(0), ys = character(0),
       groups = character(0), datasets = character(0),
       code = character(0), missing = character(0))
}

.gg_pin_meta <- function(pin_store, pid) {
  if (is.null(pin_store) || is.null(pid) || !nzchar(pid)) return(NULL)
  full <- tryCatch(pin_store$list_full(), error = function(e) NULL)
  if (is.list(full) && !is.null(names(full)) && pid %in% names(full)) {
    hit <- full[[pid]]
    if (is.list(hit)) return(hit)
  }
  lst <- tryCatch(pin_store$list(), error = function(e) NULL)
  if (is.list(lst)) {
    for (it in lst) {
      if (is.list(it) && identical(.gg_first_text(it$id) %||% "", pid)) return(it)
    }
  }
  NULL
}

.gg_pin_get <- function(pin_store, pid) {
  if (is.null(pin_store)) return(list(ok = FALSE, raw = NULL, err = "未提供 pin_store"))
  fn <- tryCatch(pin_store$get, error = function(e) NULL)
  if (!is.function(fn)) return(list(ok = FALSE, raw = NULL, err = "pin_store 缺少 get()"))
  tryCatch(list(ok = TRUE, raw = fn(pid), err = NULL),
           error = function(e) list(ok = FALSE, raw = NULL, err = conditionMessage(e)))
}

# 结构化合并：子图（含嵌套拼图）的 geoms/X/Y/分组/数据集/code/missing 全部向上汇总，
# 不再从展示行反解析（展示行里的 "none"/"拼图（…）" 不是数据）。
.gg_add_info <- function(a, b) {
  for (k in c("geoms", "xs", "ys", "groups", "datasets", "code", "missing")) {
    a[[k]] <- unique(c(a[[k]] %||% character(0), b[[k]] %||% character(0)))
  }
  a
}

# 一个 spec 自己的数据集标签（结构化值：name > id > type > dataset > data$name）；
# 默认占位源 {type:"none"} / "none" 不算真实数据集，返回 NULL。
.gg_own_dataset_label <- function(spec) {
  if (!is.list(spec)) return(NULL)
  data_spec <- spec[["data"]]
  src <- if (is.list(data_spec)) data_spec[["source"]] else NULL
  label <- if (is.list(src)) {
    .gg_first_text_any(list(src[["name"]], src[["id"]], src[["type"]]))
  } else {
    .gg_first_text(src)
  }
  if (is.null(label)) label <- .gg_first_text(spec[["dataset"]])
  if (is.null(label) && is.list(data_spec)) label <- .gg_first_text(data_spec[["name"]])
  if (is.null(label)) return(NULL)
  if (identical(tolower(trimws(label)), "none")) return(NULL)
  label
}

# 统一的结构化摘要（普通 spec 与拼图 spec 通用；拼图槽位按 pin_store 递归展开）
.gg_spec_info <- function(spec, pin_store = NULL,
                          .seen = character(0), .depth = 0L) {
  info <- .gg_empty_spec_info()
  if (!is.list(spec)) return(info)

  combine <- spec[["combine"]]
  combine_on <- is.list(combine) && isTRUE(combine[["active"]])
  slots <- if (is.list(combine)) combine[["slots"]] else NULL
  if (!is.list(slots)) slots <- list()

  if (combine_on && length(slots)) {
    own <- .gg_own_dataset_label(spec)
    if (!is.null(own)) info$datasets <- own
    for (i in seq_along(slots)) {
      sl <- slots[[i]]
      if (!is.list(sl)) {
        info$missing <- c(info$missing, sprintf("#%d（槽位格式非法）", i))
        next
      }
      pid <- .gg_first_text(sl[["pin"]])
      if (is.null(pid)) pid <- sprintf("#%d", i)

      # 兼容槽位内联子 spec 的形状
      sub <- sl[["spec"]]
      if (is.list(sub)) {
        if (.depth >= 8L) {
          info$missing <- c(info$missing, sprintf("%s（拼图嵌套过深）", pid))
          next
        }
        child <- tryCatch(.gg_spec_info(sub, pin_store = pin_store,
                                        .seen = .seen, .depth = .depth + 1L),
                          error = function(e) {
                            m <- .gg_empty_spec_info()
                            m$missing <- sprintf("%s（子图解析失败）", pid)
                            m
                          })
        info <- .gg_add_info(info, child)
        next
      }
      if (is.null(pin_store)) next   # 未提供 pin_store：保持旧版仅列槽位号的行为
      if (!grepl("^P[0-9]+$", pid)) {
        info$missing <- c(info$missing, sprintf("%s（pin 编号无效）", pid))
        next
      }

      meta <- .gg_pin_meta(pin_store, pid)
      g <- .gg_pin_get(pin_store, pid)
      if (!isTRUE(g$ok)) {
        info$missing <- c(info$missing, sprintf("%s（读取失败：%s）", pid, g$err %||% "未知错误"))
        next
      }
      raw <- g$raw
      if (is.null(raw) || !is.character(raw) || length(raw) < 1L ||
          is.na(raw[[1L]]) || !nzchar(trimws(raw[[1L]]))) {
        mtype <- if (is.list(meta)) .gg_first_text(meta[["type"]]) else NULL
        if (identical(mtype, "code")) {
          info$code <- unique(c(info$code, pid))
        } else if (is.null(meta)) {
          info$missing <- c(info$missing, sprintf("%s（条目不存在）", pid))
        } else {
          info$missing <- c(info$missing, sprintf("%s（无可用规格）", pid))
        }
        next
      }
      if (pid %in% .seen) {
        info$missing <- c(info$missing, sprintf("%s（循环引用）", pid))
        next
      }
      if (.depth >= 8L) {
        info$missing <- c(info$missing, sprintf("%s（拼图嵌套过深）", pid))
        next
      }
      parsed <- tryCatch(jsonlite::fromJSON(as.character(raw[[1L]]), simplifyVector = FALSE),
                         error = function(e) e)
      if (inherits(parsed, "error") || !is.list(parsed)) {
        info$missing <- c(info$missing, sprintf("%s（规格 JSON 无法解析）", pid))
        next
      }
      child <- tryCatch(.gg_spec_info(parsed, pin_store = pin_store,
                                      .seen = unique(c(.seen, pid)), .depth = .depth + 1L),
                        error = function(e) {
                          m <- .gg_empty_spec_info()
                          m$missing <- sprintf("%s（子图解析失败）", pid)
                          m
                        })
      info <- .gg_add_info(info, child)
    }
    return(info)
  }

  layers <- spec[["layers"]]
  if (!is.list(layers)) layers <- list()
  if (length(layers)) {
    visible <- Filter(function(l) is.list(l) && !identical(l[["visible"]], FALSE), layers)
    geoms <- unique(unlist(lapply(visible, function(l) .gg_first_text(l[["geom"]]))))
    info$geoms <- .gg_text_values(geoms)
    collect <- function(keys) {
      vals <- character(0)
      for (l in visible) {
        for (x in .gg_aes_values(l[["aes"]], keys)) {
          if (!(x %in% vals)) vals <- c(vals, x)
        }
      }
      vals
    }
    info$xs <- collect(c("x", "xend", "xmin", "xmax"))
    info$ys <- collect(c("y", "yend", "ymin", "ymax"))
    info$groups <- collect(c("color", "colour", "fill", "group"))
  } else {
    # 扁平形状：{ geom, x, y, color, dataset }（早期 pin / 手工构造）
    g <- .gg_first_text(spec[["geom"]])
    if (!is.null(g)) info$geoms <- g
    x <- .gg_first_text_any(list(spec[["x"]], spec[["xvar"]]))
    if (!is.null(x)) info$xs <- x
    y <- .gg_first_text_any(list(spec[["y"]], spec[["yvar"]]))
    if (!is.null(y)) info$ys <- y
    grp <- .gg_first_text_any(list(spec[["color"]], spec[["fill"]], spec[["group"]]))
    if (!is.null(grp)) info$groups <- grp
  }
  own <- .gg_own_dataset_label(spec)
  if (!is.null(own)) info$datasets <- own
  info
}

.gg_spec_patchwork_info_for <- function(spec, pin_store = NULL) {
  if (!is.list(spec)) return(NULL)
  combine <- spec[["combine"]]
  if (!is.list(combine) || !isTRUE(combine[["active"]])) return(NULL)
  slots <- combine[["slots"]]
  if (!is.list(slots) || !length(slots)) return(NULL)
  tryCatch(.gg_spec_info(spec, pin_store), error = function(e) .gg_empty_spec_info())
}

#' 从绘图规格里抽一张"图形要素"小表（可选；可公开调用，pin_store/state 可选）
#'
#' 真实 spec 的映射在 spec$layers[[i]]$aes 里，aes 的值是
#' {map: "wt"} / {value: 5} / {expr: "..."} 等对象，不是裸字符串；
#' 隐藏图层（visible = FALSE）不参与出图，也不计入摘要。
#' 多层/多美学通道按通道合并去重（color/colour/fill/group 都算分组通道）。
#' 拼图规格（combine$active + slots）没有顶层 layers：除槽位号外，给出 pin_store
#' （或 state 里的 state$pin_store）时会按 pin 解析子图规格并汇总可见层/数据集；
#' code pin 标为代码图槽位，缺失/损坏/循环引用标为未知槽位。
gg_contract_spec_table <- function(spec, pin_store = NULL, state = NULL) {
  .gg_spec_table_impl(spec, pin_store = .gg_contract_pin_store(pin_store, state))
}

.gg_spec_table <- function(spec, pin_store = NULL, state = NULL) {
  .gg_spec_table_impl(spec, pin_store = .gg_contract_pin_store(pin_store, state))
}

.gg_spec_table_impl <- function(spec, pin_store = NULL,
                                .seen = character(0), .depth = 0L) {
  if (is.null(spec) || !is.list(spec)) return(NULL)

  rows <- list()
  pw_info <- NULL
  push <- function(k, v) {
    ks <- .gg_first_text(k)
    vs <- .gg_first_text(v)
    if (is.null(ks) || is.null(vs)) return(invisible(NULL))
    rows[[length(rows) + 1L]] <<- list(ks, vs)
    invisible(NULL)
  }

  layers <- spec[["layers"]]
  if (!is.list(layers)) layers <- list()
  visible <- Filter(function(l) is.list(l) && !identical(l[["visible"]], FALSE), layers)

  combine <- spec[["combine"]]
  combine_on <- is.list(combine) && isTRUE(combine[["active"]])
  slots <- if (is.list(combine)) combine[["slots"]] else NULL
  if (!is.list(slots)) slots <- list()

  if (combine_on && length(slots)) {
    info <- tryCatch(.gg_spec_info(spec, pin_store, .seen = .seen, .depth = .depth),
                     error = function(e) .gg_empty_spec_info())
    pw_info <- info
    push("图形类型", sprintf("拼图（%d 个槽位）", length(slots)))
    labels <- character(0)
    for (i in seq_along(slots)) {
      sl <- slots[[i]]
      if (!is.list(sl)) next
      pid <- .gg_first_text(sl[["pin"]]) %||% sprintf("#%d", i)
      op <- if (i > 1L) (.gg_first_text(sl[["op"]]) %||% "+") else ""
      labels <- c(labels, if (nzchar(op)) paste(op, pid) else pid)
    }
    if (length(labels)) push("拼图槽位", paste(labels, collapse = " "))
    if (length(info$geoms)) push("图层类型", paste(info$geoms, collapse = "、"))
    if (length(info$xs)) push("X 轴", paste(info$xs, collapse = "、"))
    if (length(info$ys)) push("Y 轴", paste(info$ys, collapse = "、"))
    if (length(info$groups)) push("分组", paste(info$groups, collapse = "、"))
    if (length(info$code)) push("代码图槽位", paste(info$code, collapse = "、"))
    if (length(info$missing)) push("未知槽位", paste(info$missing, collapse = "、"))
  } else if (length(layers)) {
    geoms <- unique(unlist(lapply(visible, function(l) .gg_first_text(l[["geom"]]))))
    geoms <- .gg_text_values(geoms)
    if (length(geoms)) push("图形类型", paste(geoms, collapse = "、"))

    collect <- function(keys) {
      vals <- character(0)
      for (l in visible) {
        for (x in .gg_aes_values(l[["aes"]], keys)) {
          if (!(x %in% vals)) vals <- c(vals, x)
        }
      }
      vals
    }
    push("X 轴", paste(collect(c("x", "xend", "xmin", "xmax")), collapse = "、"))
    push("Y 轴", paste(collect(c("y", "yend", "ymin", "ymax")), collapse = "、"))
    push("分组", paste(collect(c("color", "colour", "fill", "group")), collapse = "、"))
  } else {
    # 扁平形状：{ geom, x, y, color, dataset }（早期 pin / 手工构造）
    push("图形类型", spec[["geom"]])
    push("X 轴", .gg_first_text_any(list(spec[["x"]], spec[["xvar"]])))
    push("Y 轴", .gg_first_text_any(list(spec[["y"]], spec[["yvar"]])))
    push("分组", .gg_first_text_any(list(spec[["color"]], spec[["fill"]], spec[["group"]])))
  }

  # 数据集：真实形状 data$source；用户数据源优先 name，其次 id，最后 type
  data_spec <- spec[["data"]]
  src <- if (is.list(data_spec)) data_spec[["source"]] else NULL
  label_src <- NULL
  if (is.list(src)) {
    label_src <- .gg_first_text_any(list(src[["name"]], src[["id"]], src[["type"]]))
  } else {
    label_src <- .gg_first_text(src)
  }
  if (is.null(label_src)) label_src <- .gg_first_text(spec[["dataset"]])
  if (is.null(label_src) && is.list(data_spec)) label_src <- .gg_first_text(data_spec[["name"]])
  # 默认占位数据源 {type:"none"} 不是真实数据集，展示表也不把它写成数据集
  if (!is.null(label_src) && identical(tolower(trimws(label_src)), "none")) label_src <- NULL
  pw_ds_txt <- ""
  pw_ds_consumed <- FALSE
  sub_datasets <- character(0)
  if (!is.null(pw_info) && length(pw_info$datasets)) {
    sub_datasets <- pw_info$datasets
    # pw_info$datasets 首个（若有）是顶层自己真实数据集；这里只要各子图数据集。
    own_lab <- .gg_own_dataset_label(spec)
    if (!is.null(own_lab)) {
      hit <- match(own_lab, sub_datasets)
      if (!is.na(hit)) sub_datasets <- sub_datasets[-hit]
    }
  }
  if (length(sub_datasets)) {
    pw_ds_txt <- paste(sub_datasets, collapse = "、")
    # 顶层无数据源（拼图常见）或仅默认 none 时，用各 pin 的数据集汇总代替
    if (is.null(label_src)) {
      label_src <- pw_ds_txt
      pw_ds_consumed <- TRUE
    }
  }
  push("数据集", label_src)
  if (nzchar(pw_ds_txt) && !pw_ds_consumed) push("子图数据集", pw_ds_txt)

  if (!length(rows)) return(NULL)
  list(
    caption = "表 1　图形要素",
    columns = c("项目", "设置"),
    rows = rows
  )
}

# ---- 轻量校验（与 medstat / meta-master / clinmodel 同一套规则）--------------

.gg_contract_validate_impl <- function(result, strict = TRUE) {
  probs <- character(0)
  add <- function(...) probs <<- c(probs, paste0(...))

  if (!is.list(result) || is.data.frame(result) || is.null(names(result))) {
    return("FATAL: 结果不是对象")
  }

  # 必填标量字符串：拒绝 NA / 零长度 / 数值 / 向量
  if (!.gg_has_field(result, "method") || !.gg_is_scalar_chr(.gg_field(result, "method")))
    add("FATAL: method 必须为非空字符串")
  if (!.gg_has_field(result, "title") || !.gg_is_scalar_chr(.gg_field(result, "title")))
    add("FATAL: title 必须为非空字符串")

  # schema / tool / ts 类型与枚举
  if (.gg_has_field(result, "schema")) {
    schema <- .gg_field(result, "schema")
    if (!is.null(schema)) {
      if (!.gg_is_scalar_chr(schema)) {
        add("FATAL: schema 必须为非空字符串")
      } else if (!startsWith(schema, "medsuite.result/1")) {
        add("FATAL: schema 版本不受支持：", schema)
      }
    }
  }
  tool <- .gg_field(result, "tool")
  if (.gg_has_field(result, "tool") && !is.null(tool)) {
    if (!.gg_is_scalar_chr(tool)) {
      add("FATAL: tool 必须为非空字符串")
    } else if (!(tool %in% c("medstat", "meta", "clinmodel", "glyph"))) {
      add("FATAL: tool 不受支持：", tool)
    }
  }
  # Glyph 结果必须有图；其他工具的 figures 允许为空数组或省略
  require_fig <- is.null(tool) ||
    (is.character(tool) && length(tool) == 1L && identical(tool, "glyph"))

  if (.gg_has_field(result, "ts") && !is.null(.gg_field(result, "ts"))) {
    if (!.gg_is_scalar_chr(.gg_field(result, "ts")))
      add("FATAL: ts 必须为非空字符串")
  }
  if (.gg_has_field(result, "n") && !is.null(.gg_field(result, "n"))) {
    nval <- .gg_field(result, "n")
    if (!is.numeric(nval) || length(nval) != 1L || is.na(nval) ||
        !is.finite(nval) || nval != floor(nval))
      add("FATAL: n 必须为整数或 null")
  }
  for (key in c("snap", "snap_hash")) {
    if (.gg_has_field(result, key) && !is.null(.gg_field(result, key))) {
      if (!.gg_is_scalar_chr(.gg_field(result, key)))
        add(sprintf("FATAL: %s 必须为非空字符串或 null", key))
    }
  }
  if (.gg_has_field(result, "duration_s") && !is.null(.gg_field(result, "duration_s"))) {
    dval <- .gg_field(result, "duration_s")
    if (!is.numeric(dval) || length(dval) != 1L || is.na(dval) ||
        !is.finite(dval) || dval < 0)
      add("FATAL: duration_s 必须为非负数值")
  }
  if (.gg_has_field(result, "premise") && !is.null(.gg_field(result, "premise"))) {
    if (!.gg_is_array(.gg_field(result, "premise")))
      add("FATAL: premise 应为数组")
  }
  if (.gg_has_field(result, "rows") && !is.null(.gg_field(result, "rows"))) {
    if (!.gg_is_array(.gg_field(result, "rows")))
      add("FATAL: rows 应为数组")
  }

  # extras 必须是 JSON 对象（具名 list），空对象不能是 []；geoms 必须是字符串数组
  if (.gg_has_field(result, "extras") && !is.null(.gg_field(result, "extras"))) {
    ex <- .gg_field(result, "extras")
    ex_names <- if (is.list(ex)) names(ex) else NULL
    ex_obj <- is.list(ex) && !is.data.frame(ex) && !is.null(ex_names) &&
      length(ex_names) == length(ex) &&
      (length(ex) == 0L || all(!is.na(ex_names) & nzchar(ex_names)))
    if (!ex_obj) {
      add("FATAL: extras 必须为对象（空对象用 {} 而非 []）")
    } else if (.gg_has_field(ex, "geoms") && !is.null(ex[["geoms"]])) {
      if (!.gg_string_array(ex[["geoms"]], min_len = 0L, non_empty = TRUE))
        add("FATAL: extras.geoms 必须为非空字符串数组")
    }
  }

  # tables 必填；畸形结构只返回消息，绝不抛错
  tabs <- .gg_field(result, "tables")
  if (!.gg_has_field(result, "tables") || is.null(tabs)) {
    add("FATAL: 缺少 tables（空表用 []）")
  } else if (!is.list(tabs) || is.data.frame(tabs) || !.gg_is_array(tabs)) {
    add("FATAL: tables 应为数组")
  } else {
    for (ti in seq_along(tabs)) {
      tb <- tabs[[ti]]
      tag <- sprintf("表 %d", ti)
      if (!is.list(tb) || is.data.frame(tb) || is.null(names(tb))) {
        add("FATAL: ", tag, " 不是对象")
        next
      }
      for (key in c("caption", "note")) {
        if (.gg_has_field(tb, key) && !is.null(tb[[key]]) &&
            !.gg_is_scalar_chr(tb[[key]], allow_empty = TRUE))
          add("FATAL: ", tag, " 的 ", key, " 必须为字符串")
      }

      cols <- .gg_field(tb, "columns")
      cols_ok <- FALSE
      if (!.gg_has_field(tb, "columns") || is.null(cols)) {
        add("FATAL: ", tag, " 缺少 columns")
      } else if (!.gg_string_array(cols, min_len = 1L, non_empty = TRUE)) {
        add("FATAL: ", tag, " 的 columns 必须为非空字符串数组")
      } else {
        cols_ok <- TRUE
      }
      ncols <- if (cols_ok) length(cols) else NA_integer_

      # groups：数组；每项 {label:string, span:正整数}；span 之和须等于列数
      if (.gg_has_field(tb, "groups") && !is.null(tb[["groups"]])) {
        grps <- tb[["groups"]]
        if (!is.list(grps) || !.gg_is_array(grps)) {
          add("FATAL: ", tag, " 的 groups 应为数组")
        } else if (length(grps) > 0L) {
          spans <- integer(length(grps))
          grp_ok <- TRUE
          for (gi in seq_along(grps)) {
            g <- grps[[gi]]
            if (!is.list(g) || is.null(names(g))) {
              add("FATAL: ", tag, " 的 groups 第 ", gi, " 项应为对象")
              grp_ok <- FALSE
              spans[[gi]] <- 0L
              next
            }
            if (!.gg_is_scalar_chr(.gg_field(g, "label"))) {
              add("FATAL: ", tag, " 的 groups 第 ", gi, " 项缺少字符串 label")
              grp_ok <- FALSE
            }
            sp <- .gg_field(g, "span")
            if (!is.numeric(sp) || length(sp) != 1L || is.na(sp) ||
                !is.finite(sp) || sp != floor(sp) || sp < 1) {
              add("FATAL: ", tag, " 的 groups 第 ", gi, " 项 span 必须为正整数")
              grp_ok <- FALSE
              spans[[gi]] <- 0L
            } else {
              spans[[gi]] <- as.integer(sp)
            }
          }
          if (grp_ok && cols_ok && sum(spans) != ncols)
            add(sprintf("FATAL: %s 的 groups span 之和为 %d，应等于 columns 长度 %d",
                        tag, sum(spans), ncols))
        }
      }

      rows <- .gg_field(tb, "rows")
      if (!.gg_has_field(tb, "rows") || is.null(rows)) {
        add("FATAL: ", tag, " 缺少 rows")
      } else if (!is.list(rows) || !.gg_is_array(rows)) {
        add("FATAL: ", tag, " 的 rows 必须为数组")
      } else {
        for (ri in seq_along(rows)) {
          row <- rows[[ri]]
          if (!.gg_is_array(row)) {
            add("FATAL: ", tag, " 第 ", ri, " 行必须为数组")
            next
          }
          rlen <- length(row)
          if (cols_ok && rlen != ncols) {
            add(sprintf("FATAL: %s 第 %d 行有 %d 列，表头 %d 列",
                        tag, ri, rlen, ncols))
          }
          num_hit <- FALSE
          na_hit <- FALSE
          bad_cell <- FALSE
          for (ci in seq_along(row)) {
            cell <- row[[ci]]
            if (!is.atomic(cell) || length(cell) != 1L || is.logical(cell)) {
              bad_cell <- TRUE
              next
            }
            if (is.na(cell)) {
              na_hit <- TRUE
              next
            }
            if (is.numeric(cell)) num_hit <- TRUE
            else if (!is.character(cell)) bad_cell <- TRUE
          }
          if (bad_cell) add("FATAL: ", tag, " 第 ", ri, " 行含非标量或非法类型单元格")
          if (num_hit && strict) add("WARN: ", tag, " 第 ", ri, " 行含数字类型")
          if (na_hit && strict) add("WARN: ", tag, " 第 ", ri, " 行含缺失值")
        }
      }
    }
  }

  # figures：数组（恒为 ["..."]，不能是标量字符串）；每项为非空字符串
  figs <- .gg_field(result, "figures")
  if (.gg_has_field(result, "figures") && !is.null(figs)) {
    if (!.gg_string_array(figs, min_len = 0L, non_empty = TRUE)) {
      add("FATAL: figures 必须为非空字符串数组")
    } else if (require_fig && length(figs) == 0L) {
      add("FATAL: 图形工作台的结果必须含至少一张图")
    }
  } else if (require_fig) {
    add("FATAL: 图形工作台的结果必须含至少一张图")
  }

  # notes：若给出则必须是字符串数组
  if (.gg_has_field(result, "notes") && !is.null(.gg_field(result, "notes"))) {
    if (!.gg_string_array(.gg_field(result, "notes"), min_len = 0L, non_empty = TRUE))
      add("FATAL: notes 必须为非空字符串数组")
  }

  probs
}

#' 校验契约 Result；任何畸形输入都只返回字符消息，不抛错
gg_contract_validate <- function(result, strict = TRUE) {
  tryCatch(.gg_contract_validate_impl(result, isTRUE(strict)),
           error = function(e) paste0("FATAL: 契约校验异常：", conditionMessage(e)))
}

#' 是否无 FATAL（WARN 不影响）；对任意输入恒返回标量 logical
gg_contract_conforming <- function(result) {
  probs <- tryCatch(gg_contract_validate(result, strict = FALSE),
                    error = function(e) paste0("FATAL: ", conditionMessage(e)))
  probs <- as.character(probs)
  probs <- probs[!is.na(probs)]
  isTRUE(!any(grepl("^FATAL:", probs)))
}
