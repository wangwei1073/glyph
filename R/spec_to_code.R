# Glyph - spec -> R 代码生成器
# spec 是前端产出的声明式绘图规格（JSON）；本文件把它编译为可读、可复制的
# 规范 R 代码。渲染管线唯一：/api/render 即 eval 本文件生成的代码。

# ---- 局部工具 ---------------------------------------------------------------
.enc <- function(x) r_literal(x)

# 参数值类型纠正：前端控件回传的可能是字符串，R 侧要求强类型。
# bool  "false" → FALSE   number "2" → 2   shape "15" → 15   空串 → NULL
# 颜色 / 线型 / 枚举 / 表达式保持原样
.coerce_param_value <- function(pnm, v) {
  if (!is.character(v) || length(v) != 1) return(v)
  s <- trimws(v)
  if (!nzchar(s)) return(NULL)                    # 清空字段
  low <- tolower(s)
  if (low %in% c("true", "false")) return(identical(low, "true"))
  # 纯数字一律转数值（shape / size / linewidth / alpha / bins ...）
  if (grepl("^-?[0-9]+([.][0-9]+)?$", s) || grepl("^-?[0-9.]*[eE][-+]?[0-9]+$", s)) {
    return(as.numeric(s))
  }
  # 数据里本来就存在的字符串（如分组名）不能乱转，其余保持原值
  v
}
# 合并调用参数：支持位置参数（name 为 ""）
.args_line <- function(args) {
  if (!length(args)) return("")
  nms <- names(args) %||% rep("", length(args))
  nms[is.na(nms)] <- ""
  vals <- unlist(args, use.names = FALSE)
  parts <- ifelse(nms == "", vals, paste0(nms, " = ", vals))
  paste0(parts, collapse = ", ")
}

# aes() 参数行：映射与表达式
.aes_line <- function(aes) {
  if (!length(aes)) return(NULL)
  parts <- character(0)
  for (nm in names(aes)) {
    raw <- aes[[nm]]
    v <- r_aes_value(raw)
    if (is.null(v) || !nzchar(trimws(v))) next
    # 只有真正的列名映射才转成反引号符号：表达式/常量保持原样，
    # 否则 aes(x = "setosa") 之类的常量字符串会被误改。
    if (!is_expr_spec(raw) && is.list(raw) && !is.null(raw$map)) {
      v <- r_backtick(as.character(raw$map))
    }
    parts <- c(parts, paste0(nm, " = ", v))
  }
  if (!length(parts)) return(NULL)
  paste0("aes(", paste(parts, collapse = ", "), ")")
}

# ---- 扩展函数限定名 ---------------------------------------------------------
# ggplot2 自身的函数保持裸名（如 geom_point），扩展包函数写成 pkg::fn。
# 这样生成的代码在任何只 library(ggplot2) 的环境里都能跑，
# 也避免与用户环境里的同名函数冲突。
.qualified_fn <- function(fn, pkg) {
  fn <- as.character(fn %||% "")
  if (!nzchar(fn)) return(fn)
  pkg <- as.character(pkg %||% "ggplot2")
  # 已带前缀（如 "ggpubr::stat_compare_means"）则原样返回
  if (grepl("::", fn, fixed = TRUE)) return(fn)
  if (identical(pkg, "ggplot2") || !nzchar(pkg)) return(fn)
  paste0(pkg, "::", fn)
}

# ---- 多重标度（ggnewscale）--------------------------------------------------
# ggnewscale 的 new_scale_fill() 不是图层，而是「插在图层之间的标记」：
#   ggplot() + geom_a(...) + new_scale_fill() + geom_b(...)
# 本项目用图层的 resetScale 字段表达：该层之前插入对应的 new_scale_*()。
# resetScale 取值：字符串或字符串数组，如 "fill" / c("fill","colour")。

.reset_scale_fns <- list(
  fill = "new_scale_fill", colour = "new_scale_colour", color = "new_scale_color",
  size = "new_scale", alpha = "new_scale", shape = "new_scale",
  linetype = "new_scale", linewidth = "new_scale"
)

# 返回 new_scale_*() 调用（可能多行），无可插入内容时返回 NULL
.reset_scale_line <- function(rs) {
  if (is.null(rs)) return(NULL)
  keys <- as.character(unlist(rs))
  keys <- keys[nzchar(keys)]
  if (!length(keys)) return(NULL)
  if (!.ggspec_has_pkg("ggnewscale")) {
    return("NULL  # 多重标度需要 ggnewscale 包，当前未安装")
  }
  lines <- character(0)
  for (k in keys) {
    fn <- .reset_scale_fns[[k]]
    if (is.null(fn)) fn <- "new_scale"
    lines <- c(lines, sprintf("ggnewscale::%s()", fn))
  }
  if (length(lines)) lines else NULL
}

# 图层调用
.layer_call <- function(layer, meta) {
  geom_name <- layer$geom %||% "point"
  gmeta <- meta$geom_by_name[[geom_name]]
  fn <- gmeta$fn %||% paste0("geom_", geom_name)
  # 扩展包的图层函数不在 ggplot2 命名空间里，必须写成 pkg::fn，
  # 否则渲染时报「没有 geom_xxx 这个函数」（ggbeeswarm / ggtext / ggside 等）
  fn <- .qualified_fn(fn, gmeta$package %||% "ggplot2")

  args <- list()
  aes_line <- .aes_line(layer$aes)
  if (!is.null(aes_line)) args[["mapping"]] <- aes_line

  # stat
  stat <- layer$stat %||% ""
  if (nzchar(stat) && !identical(stat, gmeta$defaultStat %||% "identity")) {
    args[["stat"]] <- r_string(stat)
  }

  # position
  pos <- layer$position %||% NULL
  if (!is.null(pos) && !is.null(pos$type) && nzchar(pos$type)) {
    pargs <- list()
    for (pnm in names(pos$params %||% list())) {
      if (has_val(pos$params[[pnm]])) pargs[[pnm]] <- .enc(pos$params[[pnm]])
    }
    if (identical(pos$type, "identity") && !length(pargs)) {
      # identity 无参数 → 不输出
    } else {
      pfn <- meta$position_fn[[pos$type]] %||% paste0("position_", pos$type)
      pfn <- .qualified_fn(pfn, meta$fn_package[[pfn]] %||% "ggplot2")   # 先用裸名查包名
      args[["position"]] <- paste0(pfn, "(", .args_line(pargs), ")")
    }
  }

  # geom/stat 参数
  for (pnm in names(layer$params %||% list())) {
    v <- layer$params[[pnm]]
    if (!has_val(v)) next
    v <- .coerce_param_value(pnm, v)
    args[[pnm]] <- .enc(v)
  }
  # 常量美学
  for (pnm in names(layer$aesParams %||% list())) {
    if (has_val(layer$aesParams[[pnm]])) args[[pnm]] <- .enc(layer$aesParams[[pnm]])
  }

  if (identical(layer$showLegend, FALSE)) args[["show.legend"]] <- "FALSE"
  if (identical(layer$inheritAes, FALSE)) args[["inherit.aes"]] <- "FALSE"

  paste0(fn, "(", .args_line(args), ")")
}

# 标度调用
.scale_call <- function(sc, meta) {
  aes <- sc$aes; type <- sc$type
  key <- paste0(aes, "|", type)
  fn <- meta$scale_fn[[key]]
  if (is.null(fn)) return(list(code = NULL, warn = sprintf("未找到标度函数 scale_%s_%s", aes, type)))
  fn <- .qualified_fn(fn, meta$fn_package[[fn]] %||% "ggplot2")   # 先用裸名查包名再加前缀
  args <- list()
  for (pnm in names(sc$params %||% list())) {
    if (has_val(sc$params[[pnm]])) args[[pnm]] <- .enc(sc$params[[pnm]])
  }
  if (has_val(sc$position)) args[["position"]] <- .enc(sc$position)
  # 次轴
  sa <- sc$secAxis
  if (!is.null(sa) && has_val(sa$transform %||% NULL)) {
    sa_args <- list(enc2utf8(as.character(sa$transform)))
    if (has_val(sa$name)) sa_args[["name"]] <- .enc(sa$name)
    if (has_val(sa$breaks)) sa_args[["breaks"]] <- .enc(sa$breaks)
    if (has_val(sa$labels)) sa_args[["labels"]] <- .enc(sa$labels)
    args[["sec.axis"]] <- paste0("sec_axis(", .args_line(sa_args), ")")
  }
  list(code = paste0(fn, "(", .args_line(args), ")"), warn = NULL)
}

# coord
.coord_call <- function(coord, meta) {
  if (is.null(coord) || is.null(coord$type) || !nzchar(coord$type)) return(NULL)
  type <- coord$type
  flip <- isTRUE(coord$flip)
  fn <- meta$coord_fn[[type]] %||% paste0("coord_", type)
  fn <- .qualified_fn(fn, meta$fn_package[[fn]] %||% "ggplot2")
  args <- list()
  for (pnm in names(coord$params %||% list())) {
    if (has_val(coord$params[[pnm]])) args[[pnm]] <- .enc(coord$params[[pnm]])
  }
  if (flip) {
    # coord_flip 只支持 xlim/ylim/expand/clip
    keep <- intersect(names(args), c("xlim", "ylim", "expand", "clip"))
    args <- args[keep]
    fn <- "coord_flip"
  }
  paste0(fn, "(", .args_line(args), ")")
}

# 分面
.facet_call <- function(facet, meta) {
  if (is.null(facet) || is.null(facet$type) || !nzchar(facet$type) || facet$type == "none") return(NULL)
  vars_of <- function(vs) {
    vs <- vs[vapply(vs, function(v) has_val(v), logical(1))]
    if (!length(vs)) return(NULL)
    parts <- vapply(vs, function(v) {
      if (is_expr_spec(v)) return(enc2utf8(as.character(v$expr)))
      if (is.list(v)) {
        if (!is.null(v$expr)) return(enc2utf8(as.character(v$expr)))
        if (!is.null(v$map)) {
          key <- as.character(v$map)[1]
          return(if (!is.na(key) && nzchar(key)) r_backtick(key) else "")
        }
        if (!is.null(v$value)) return(r_literal(v$value))
      }
      key <- as.character(v)[1]
      if (is.na(key) || !nzchar(trimws(key))) return("")
      # 前端 facet 下拉传来的纯字符串一律是列名（含 "." / "~grp" 等字面列名）；
      # 公式/表达式只能通过 {expr: "..."} 表示，不能用字符串猜测公式。
      r_backtick(key)
    }, character(1))
    parts <- parts[nzchar(parts)]
    if (!length(parts)) return(NULL)
    paste0("vars(", paste(parts, collapse = ", "), ")")
  }
  args <- list()
  if (identical(facet$type, "wrap")) {
    fv <- vars_of(facet$vars %||% list())
    if (is.null(fv)) return(NULL)
    args[["facets"]] <- fv
  } else if (identical(facet$type, "grid")) {
    rows <- vars_of(facet$rows %||% list()); cols <- vars_of(facet$cols %||% list())
    if (is.null(rows) && is.null(cols)) return(NULL)
    if (!is.null(rows)) args[["rows"]] <- rows
    if (!is.null(cols)) args[["cols"]] <- cols
  } else return(NULL)
  for (pnm in names(facet$params %||% list())) {
    if (has_val(facet$params[[pnm]])) args[[pnm]] <- .enc(facet$params[[pnm]])
  }
  paste0("facet_", facet$type, "(", .args_line(args), ")")
}

# labs
.labs_call <- function(labs) {
  if (!length(labs)) return(NULL)
  args <- list()
  for (nm in names(labs)) {
    v <- labs[[nm]]
    if (is.character(v) && nzchar(trimws(v)) || is_expr_spec(v)) args[[nm]] <- .enc(v)
  }
  if (!length(args)) return(NULL)
  paste0("labs(", .args_line(args), ")")
}

# guides
.guides_call <- function(guides, meta) {
  if (!length(guides)) return(NULL)
  args <- list()
  for (nm in names(guides)) {
    g <- guides[[nm]]
    if (is.character(g)) {
      if (nzchar(g)) args[[nm]] <- r_string(g)
    } else if (is.list(g) && has_val(g$type %||% NULL)) {
      gfn <- meta$guide_fn[[g$type]] %||% paste0("guide_", g$type)
      gargs <- list()
      for (pnm in names(g$params %||% list())) {
        if (has_val(g$params[[pnm]])) gargs[[pnm]] <- .enc(g$params[[pnm]])
      }
      args[[nm]] <- paste0(gfn, "(", .args_line(gargs), ")")
    }
  }
  if (!length(args)) return(NULL)
  paste0("guides(", .args_line(args), ")")
}

# 注释
.annotation_call <- function(a, meta) {
  kind <- a$kind %||% "annotate"
  if (identical(kind, "annotate")) {
    gname <- a$geom %||% "text"
    args <- list(r_string(gname))
    names(args) <- ""
    for (pnm in names(a$params %||% list())) {
      if (has_val(a$params[[pnm]])) args[[pnm]] <- .enc(a$params[[pnm]])
    }
    names(args)[1] <- ""  # 位置参数
    line <- paste0("annotate(", paste(paste0(names(args), ifelse(names(args) == "", "", " = "), args), collapse = ", "), ")")
    line
  } else if (identical(kind, "fn")) {
    fn <- meta$annotation_fn[[a$name %||% ""]] %||% paste0("annotation_", a$name %||% "")
  fn <- .qualified_fn(fn, meta$fn_package[[fn]] %||% "ggplot2")
    args <- list()
    for (pnm in names(a$params %||% list())) {
      if (has_val(a$params[[pnm]])) args[[pnm]] <- .enc(a$params[[pnm]])
    }
    paste0(fn, "(", .args_line(args), ")")
  }
}

# ---- 中文字体兜底 -----------------------------------------------------------
# ragg 下默认 sans 对部分汉字缺字（「著」「注」等会直接消失），
# 因此图形里一旦出现中文文本、且用户没指定 base_family，就自动补中文字体。
.ggspec_cjk_pattern <- "[\u4e00-\u9fff]"

.ggspec_has_cjk <- function(x) {
  if (is.null(x)) return(FALSE)
  if (is.list(x)) return(any(vapply(x, .ggspec_has_cjk, logical(1))))
  if (!is.character(x)) return(FALSE)
  any(grepl(.ggspec_cjk_pattern, x))
}

# 按平台挑选一个确定存在的中文字体；返回 NULL 表示无需/不可用
.ggspec_cjk_family <- function() {
  cands <- if (.Platform$OS.type == "windows") {
    c("Microsoft YaHei", "SimHei", "SimSun")
  } else if (identical(Sys.info()[["sysname"]], "Darwin")) {
    c("PingFang SC", "Heiti SC", "STHeiti")
  } else {
    c("Noto Sans CJK SC", "WenQuanYi Micro Hei", "Source Han Sans SC")
  }
  have <- tryCatch(systemfonts::system_fonts()$family, error = function(e) character(0))
  for (f in cands) if (f %in% have) return(f)
  NULL
}

# 需要补字体时返回一条 theme(...) 语句
.ggspec_cjk_font_line <- function(spec, meta) {
  # 用户已显式指定基础字体 → 尊重用户选择
  if (has_val((spec$theme %||% list())$args[["base_family"]])) return(NULL)
  # 只关心会落到图上的文本：labs / 注释 / 标注
  texts <- list(
    (spec$labs %||% list()),
    (spec$annotations %||% list()),
    (spec$sigMarks %||% list())
  )
  if (!.ggspec_has_cjk(texts)) return(NULL)
  fam <- .ggspec_cjk_family()
  if (is.null(fam)) return(NULL)
  sprintf("theme(text = element_text(family = %s))", r_string(fam))
}

# 主题
.theme_calls <- function(theme, meta) {
  out <- list()
  base <- theme$base %||% ""
  if (nzchar(base)) {
    tmeta <- meta$theme_by_name[[base]]
    fn <- tmeta$fn %||% paste0("theme_", base)
    fn <- .qualified_fn(fn, (tmeta$package %||% "ggplot2"))
    args <- list()
    # 只传当前主题函数接受的参数：切主题后旧参数（如 prism 的 palette）若继续传下去，
    # 会得到「参数没有用(palette = ...)」并让整张图渲染失败。
    accepted <- if (length(tmeta$args %||% list())) {
      vapply(tmeta$args, function(a) as.character(a$name %||% ""), character(1))
    } else character(0)
    for (pnm in names(theme$args %||% list())) {
      if (length(accepted) && !(pnm %in% accepted)) next
      if (has_val(theme$args[[pnm]])) args[[pnm]] <- .enc(theme$args[[pnm]])
    }
    out <- c(out, paste0(fn, "(", .args_line(args), ")"))
  }
  els <- theme$elements %||% list()
  if (length(els)) {
    parts <- character(0)
    for (nm in names(els)) {
      el <- els[[nm]]
      if (is.list(el) && isTRUE(el$blank)) {
        parts <- c(parts, paste0(nm, " = element_blank()"))
        next
      }
      if (!is.list(el)) {
        # value 型：原始 JSON 值
        if (has_val(el)) parts <- c(parts, paste0(nm, " = ", .enc(el)))
        next
      }
      if (!is.null(el$value)) {
        # unit 型 {value, unit}
        parts <- c(parts, paste0(nm, " = ", .unit_code(el)))
        next
      }
      if (!is.null(el$margins)) {
        parts <- c(parts, paste0(nm, " = ", .margin_code(el$margins)))
        next
      }
      props <- el$props %||% list()
      type <- el$type %||% "text"
      if (type %in% c("title", "text")) type <- "text"
      fnel <- switch(type, line = "element_line", rect = "element_rect",
                     point = "element_point", polygon = "element_polygon",
                     geom = "element_geom", "element_text")
      eargs <- list()
      for (pnm in names(props)) {
        if (!has_val(props[[pnm]])) next
        # element_text/element_rect 的 margin 属性是 {t,r,b,l} 结构，需生成 margin() 调用
        if (pnm == "margin" && is.list(props[[pnm]]) && !is_expr_spec(props[[pnm]])) {
          mc <- .margin_code(props[[pnm]])
          if (nzchar(mc) && mc != "margin()") eargs[[pnm]] <- mc
          next
        }
        eargs[[pnm]] <- .enc(props[[pnm]])
      }
      if (is.null(el$props) && !length(eargs)) next
      if (!length(eargs)) next
      parts <- c(parts, paste0(nm, " = ", fnel, "(", .args_line(eargs), ")"))
    }
    if (length(parts)) out <- c(out, paste0("theme(", paste(parts, collapse = ", "), ")"))
  }
  out
}

.unit_code <- function(u) {
  val <- u$value %||% 0
  unit <- u$unit %||% "pt"
  vpart <- if (is_expr_spec(val)) enc2utf8(as.character(val$expr)) else format(as.numeric(val), trim = TRUE)
  paste0("unit(", vpart, ", ", r_string(unit), ")")
}

.margin_code <- function(m) {
  parts <- character(0)
  for (k in c("t", "r", "b", "l")) {
    v <- m[[k]]
    if (is.null(v) || is.na(suppressWarnings(as.numeric(v)))) next
    parts <- c(parts, paste0(k, " = ", format(as.numeric(v), trim = TRUE)))
  }
  if (!length(parts)) return("margin()")
  paste0("margin(", paste(parts, collapse = ", "), ")")
}

# 手动编辑 -> 可复现 R 语句（追加在数据处理段之后）
.edits_code_lines <- function(ops, df_name, df = NULL) {
  lines <- character(0)
  if (!length(ops)) return(lines)
  # 有准备后数据时按列类型生成字面量（Date/POSIXct/整数/因子新水平），与编辑引擎一致
  protos <- if (is.null(df)) NULL else lapply(df, .template_of)
  lit <- function(v) {
    if (is.null(v) || length(v) == 0 || identical(v, "") || identical(v, "NA")) return("NA")
    if (length(v) == 1 && is.na(v)) return("NA")
    if (is.logical(v)) return(if (isTRUE(v)) "TRUE" else "FALSE")
    if (is.numeric(v)) {
      if (is.integer(v)) return(sprintf("%dL", v))
      return(.num_literal(v))
    }
    r_string(as.character(v))
  }
  na_lit <- function(proto) {
    if (is.null(proto)) return("NA")
    if (is.factor(proto)) return("NA")
    if (inherits(proto, "Date")) return("as.Date(NA)")
    if (inherits(proto, "POSIXct")) {
      tz <- attr(proto, "tzone")
      tz <- if (is.null(tz) || !length(tz) || is.na(tz[1])) "" else as.character(tz[1])
      return(sprintf("as.POSIXct(NA, tz = %s)", r_string(tz)))
    }
    if (is.integer(proto)) return("NA_integer_")
    if (is.logical(proto)) return("NA")
    if (is.character(proto)) return("NA_character_")
    "NA_real_"
  }
  lit_typed <- function(v, proto, row_ins = FALSE) {
    if (is.null(proto)) return(lit(v))
    if (is.null(v) || length(v) == 0) {
      # rowIns 引擎的特殊语义：NULL / 缺失值在 character 列写 ""，其余列写 NA
      if (row_ins && is.character(proto)) return('""')
      return(na_lit(proto))
    }
    if (length(v) == 1 && is.na(v)) return(na_lit(proto))
    if (is.factor(proto)) {
      if (!row_ins && (identical(v, "") || identical(v, "NA"))) return(na_lit(proto))
      return(r_string(as.character(v)))
    }
    if (identical(v, "") || identical(v, "NA")) return(na_lit(proto))
    val <- tryCatch(.coerce_value(v, proto), error = function(e) v)
    if (length(val) == 1 && is.na(val)) return(na_lit(proto))
    .fill_literal_code(val)
  }
  for (op in ops) {
    kind <- op$kind %||% ""
    if (kind == "cell" && has_val(op$col) && !is.null(op$rid)) {
      proto <- if (!is.null(protos)) protos[[op$col]] else NULL
      v <- op$value
      if (!is.null(proto) && is.factor(proto) && !is.null(v) && length(v) == 1 && !is.na(v) &&
          !identical(v, "") && !identical(v, "NA")) {
        ch <- as.character(v)
        if (!ch %in% levels(proto)) {
          col_code <- .df_col(df_name, op$col)
          lines <- c(lines, sprintf("if (!%s %%in%% levels(%s)) levels(%s) <- c(levels(%s), %s)",
                                    r_string(ch), col_code, col_code, col_code, r_string(ch)))
          levels(proto) <- c(levels(proto), ch)
          protos[[op$col]] <- proto
        }
      }
      lines <- c(lines, paste0(.df_col(df_name, op$col), "[", df_name, "$.gg_rid == ",
                               format(as.numeric(op$rid), trim = TRUE), "] <- ",
                               lit_typed(v, proto), "  # 手动编辑"))
    } else if (kind == "rowDel" && !is.null(op$rid)) {
      lines <- c(lines, paste0(df_name, " <- ", df_name, "[", df_name, "$.gg_rid != ",
                               format(as.numeric(op$rid), trim = TRUE), ", ]"))
    } else if (kind == "rowIns") {
      vals <- op$values %||% list()
      part_exprs <- character(0)
      part_names <- character(0)
      level_lines <- character(0)
      # 按数据框原型的全部用户列输出（values 未提供的列也补上），
      # 不再用 `列名 = 值` 作为 data.frame() 命名参数：row.names/check.names 等
      # 列名会被 R 当成形参吞掉或直接报多重匹配错误。
      cols <- if (!is.null(protos)) setdiff(names(protos), ".gg_rid")
              else setdiff(names(vals), ".gg_rid")
      for (col in cols) {
        proto <- if (!is.null(protos)) protos[[col]] else NULL
        v <- vals[[col]]
        if (!is.null(proto) && is.factor(proto)) {
          ch <- if (is.null(v) || (length(v) == 1 && is.na(v))) NA_character_ else as.character(v)[1]
          col_code <- .df_col(df_name, col)
          if (!is.na(ch) && !ch %in% levels(proto)) {
            level_lines <- c(level_lines, sprintf(
              "if (!%s %%in%% levels(%s)) levels(%s) <- c(levels(%s), %s)",
              r_string(ch), col_code, col_code, col_code, r_string(ch)))
            levels(proto) <- c(levels(proto), ch)
            protos[[col]] <- proto
          }
          vcode <- if (is.na(ch)) {
            sprintf("factor(NA, levels = levels(%s)%s)", col_code,
                    if (is.ordered(proto)) ", ordered = TRUE" else "")
          } else {
            sprintf("factor(%s, levels = levels(%s)%s)", r_string(ch), col_code,
                    if (is.ordered(proto)) ", ordered = TRUE" else "")
          }
          part_exprs <- c(part_exprs, vcode)
        } else {
          part_exprs <- c(part_exprs, lit_typed(v, proto, row_ins = TRUE))
        }
        part_names <- c(part_names, col)
      }
      if (!length(part_exprs) && is.null(protos)) next  # 不能 return()：会把前面的编辑语句一起丢掉
      lines <- c(lines, level_lines)
      part_exprs <- c(part_exprs, sprintf("max(c(0L, %s$.gg_rid), na.rm = TRUE) + 1L", df_name))
      part_names <- c(part_names, ".gg_rid")
      new_row <- sprintf(
        "structure(list(%s), names = c(%s), class = \"data.frame\", row.names = c(NA_integer_, -1L))",
        paste(part_exprs, collapse = ", "),
        paste(vapply(part_names, r_string, character(1)), collapse = ", "))
      lines <- c(lines, paste0(df_name, " <- rbind(", df_name, ", ", new_row, ")"))
    } else if (kind == "colRen" && has_val(op$from) && has_val(op$to)) {
      lines <- c(lines, paste0("names(", df_name, ")[names(", df_name, ") == ",
                               r_string(op$from), "] <- ", r_string(op$to)))
      if (!is.null(protos) && op$from %in% names(protos)) {
        names(protos)[names(protos) == op$from] <- op$to
      }
    } else if (kind == "colDel" && has_val(op$col)) {
      lines <- c(lines, paste0(.df_col(df_name, op$col), " <- NULL"))
      if (!is.null(protos)) protos[[op$col]] <- NULL
    }
  }
  lines
}

# 用户数据内联为 data.frame 的列值表达式（保留因子/日期/整数等类型；
# 列名由外层 structure(list(...), names=...) 统一设置，避免 data.frame() 形参吞噬列名）
.inline_col_code <- function(x, nm = NULL) {
  tz <- attr(x, "tzone")
  tz <- if (is.null(tz) || !length(tz) || is.na(tz[1])) "" else as.character(tz[1])
  if (is.factor(x)) {
    vals <- vapply(as.character(x), function(v) if (is.na(v)) "NA_character_" else r_string(v), character(1))
    lv <- vapply(levels(x), r_string, character(1))
    return(paste0("factor(c(", paste(vals, collapse = ", "),
                  "), levels = c(", paste(lv, collapse = ", "), ")",
                  if (is.ordered(x)) ", ordered = TRUE" else "", ")"))
  }
  if (!length(x)) {
    empty <- if (is.character(x)) "character(0)" else if (is.integer(x)) "integer(0)" else
      if (is.logical(x)) "logical(0)" else if (inherits(x, "Date")) "as.Date(character(0))" else
      if (inherits(x, "POSIXct")) sprintf("as.POSIXct(character(0), tz = %s)", r_string(tz)) else "numeric(0)"
    return(empty)
  }
  vals <- vapply(seq_along(x), function(i) {
    v <- x[i]
    if (is.na(v)) {
      if (is.character(x)) return("NA_character_")
      if (is.integer(x)) return("NA_integer_")
      if (is.logical(x)) return("NA")
      if (inherits(x, "Date")) return("as.Date(NA)")
      if (inherits(x, "POSIXct")) return(sprintf("as.POSIXct(NA, tz = %s)", r_string(tz)))
      return("NA_real_")
    }
    if (inherits(x, "Date")) return(sprintf("as.Date(%s)", r_string(format(v, "%Y-%m-%d"))))
    if (inherits(x, "POSIXct")) {
      s <- format(v, "%Y-%m-%d %H:%M:%OS6", tz = tz)
      return(sprintf("as.POSIXct(%s, tz = %s)", r_string(s), r_string(tz)))
    }
    if (is.logical(x)) return(if (isTRUE(v)) "TRUE" else "FALSE")
    if (is.integer(x)) return(sprintf("%dL", v))
    if (is.numeric(x)) return(.num_literal(v))
    r_string(as.character(v))
  }, character(1))
  paste0("c(", paste(vals, collapse = ", "), ")")
}

# 数据赋值行 + 加工代码。加工段直接由唯一的数据准备引擎（collect=TRUE）产出，
# 因此步骤顺序、类型语义、离群值边界、填充字面量与渲染路径完全一致。
.data_lines <- function(spec, state, df_name = "df", data_file = NULL) {
  src <- (spec$data %||% list())$source %||% list(type = "none")
  prep <- (spec$data %||% list())
  lines <- character(0)
  raw <- NULL
  if (identical(src$type, "dataset")) {
    lines <- c(lines, paste0(df_name, " <- ", src$name))
    raw <- tryCatch(dataset_load(src$name), error = function(e) NULL)
  } else if (identical(src$type, "user") && !is.null(data_file) && nzchar(data_file)) {
    # 可复现包：优先读同目录的类型化 RDS（完整保留因子/日期/时区/NA/精度）；
    # 若调用方仍传 CSV 路径则保持旧的 read.csv 行为。
    if (grepl("\\.rds$", data_file, ignore.case = TRUE)) {
      lines <- c(lines, sprintf("%s <- readRDS(%s)", df_name, r_string(data_file)))
    } else {
      lines <- c(lines, sprintf('%s <- read.csv(%s, stringsAsFactors = FALSE, check.names = FALSE, encoding = "UTF-8")',
                                df_name, r_string(data_file)))
    }
    raw <- tryCatch(state$data_store$get(src_id_of(src)), error = function(e) NULL)
  } else if (identical(src$type, "user")) {
    d <- tryCatch(state$data_store$get(src_id_of(src)), error = function(e) NULL)
    raw <- d
    inline_ok <- !is.null(d) && nrow(d) <= 30 && ncol(d) <= 6 &&
      all(vapply(d, function(x) is.numeric(x) || is.character(x) || is.factor(x) || is.logical(x) ||
                   inherits(x, "Date") || inherits(x, "POSIXct"), logical(1)))
    if (inline_ok) {
      # 内部锚列 .gg_rid 不内联给用户，改由下方统一的锚行语句补上
      keep_cols <- setdiff(names(d), ".gg_rid")
      if (length(keep_cols)) {
        vals <- vapply(keep_cols, function(nm) .inline_col_code(d[[nm]]), character(1))
        row_names <- if (nrow(d) > 0L) sprintf("c(NA_integer_, -%dL)", nrow(d)) else "integer(0)"
        lines <- c(lines, paste0(
          df_name, " <- structure(list(\n  ", paste(vals, collapse = ",\n  "),
          "\n), names = c(", paste(vapply(keep_cols, r_string, character(1)), collapse = ", "),
          "), class = \"data.frame\", row.names = ", row_names, ")"))
      } else if (".gg_rid" %in% names(d)) {
        # 零个用户列但有行数：只保留 .gg_rid 也必须构造出同 nrow 的数据框，
        # 否则后续 nrow(df)/筛选/抽样/rowIns 会从 0 行开始与引擎漂移。
        rid_vals <- .inline_col_code(d[[".gg_rid"]])
        row_names <- if (nrow(d) > 0L) sprintf("c(NA_integer_, -%dL)", nrow(d)) else "integer(0)"
        lines <- c(lines, paste0(
          df_name, " <- structure(list(", rid_vals, "), names = \".gg_rid\", ",
          "class = \"data.frame\", row.names = ", row_names, ")"))
      } else {
        n_rows <- nrow(d) %||% 0L
        row_names <- if (n_rows > 0L) sprintf("c(NA_integer_, -%dL)", n_rows) else "integer(0)"
        lines <- c(lines, paste0(
          df_name, " <- structure(list(), names = character(0), class = \"data.frame\", row.names = ",
          row_names, ")"))
      }
    } else {
      lines <- c(lines, 'df <- read.csv("your_data.csv", check.names = FALSE)  # TODO: 替换为实际数据文件路径')
    }
  } else {
    lines <- c(lines, "df <- data.frame()  # 未选择数据")
  }
  # 手动编辑的行锚：必须在筛选/抽样之前赋值，才能与渲染路径（加载时编号）保持一致
  edits <- character(0)
  es <- state$edit_store %||% NULL
  key <- .keyof(src)
  if (!is.null(es)) edits <- es$get(key)
  if (length(edits)) {
    lines <- c(lines, paste0(df_name, "$.gg_rid <- seq_len(nrow(", df_name, "))  # 编辑行锚"))
  }
  # 数据加工：直接复用准备引擎生成的代码（不要在这里另写一份实现）
  prep_df <- NULL
  prep_errors <- character(0)
  if (!is.null(raw)) {
    had_seed <- exists(".Random.seed", envir = .GlobalEnv, inherits = FALSE)
    old_seed <- if (had_seed) get(".Random.seed", envir = .GlobalEnv, inherits = FALSE) else NULL
    prep_res <- tryCatch(.prep_run(raw, prep, collect = TRUE, df_name = df_name),
                         error = function(e) e)
    if (had_seed) assign(".Random.seed", old_seed, envir = .GlobalEnv)
    else if (exists(".Random.seed", envir = .GlobalEnv, inherits = FALSE)) rm(".Random.seed", envir = .GlobalEnv)
    if (inherits(prep_res, "error")) {
      prep_errors <- c(prep_errors, paste0("数据准备: ", conditionMessage(prep_res)))
    } else if (!is.null(prep_res)) {
      lines <- c(lines, prep_res$code)
      prep_df <- prep_res$df
      prep_errors <- c(prep_errors, prep_res$prepErrors %||% character(0))
    }
  }
  if (length(edits)) lines <- c(lines, .edits_code_lines(edits, df_name, prep_df))
  attr(lines, "prepErrors") <- prep_errors
  lines
}

# 包依赖检测
.package_lines <- function(spec, meta) {
  used <- c("ggplot2")
  add_fn_pkg <- function(fn, table) {
    if (!is.null(fn) && !is.null(table[[fn]]) && !table[[fn]] %in% used) used <<- c(used, table[[fn]])
  }
  for (l in spec$layers %||% list()) {
    gn <- l$geom %||% "point"
    add_fn_pkg(meta$geom_by_name[[gn]]$fn, meta$fn_package)
    st <- l$stat %||% ""
    if (nzchar(st)) add_fn_pkg(paste0("stat_", st), meta$fn_package)
    pt <- (l$position %||% list())$type
    if (!is.null(pt) && nzchar(pt)) add_fn_pkg(meta$position_fn[[pt]], meta$fn_package)
  }
  for (sc in spec$scales %||% list()) {
    key <- paste0(sc$aes, "|", sc$type)
    add_fn_pkg(meta$scale_fn[[key]], meta$fn_package)
  }
  cd <- spec$coord
  if (!is.null(cd) && has_val(cd$type)) add_fn_pkg(meta$coord_fn[[cd$type]], meta$fn_package)
  base <- (spec$theme %||% list())$base
  if (has_val(base)) add_fn_pkg(meta$theme_by_name[[base]]$fn, meta$fn_package)
  for (g in spec$guides %||% list()) {
    if (is.list(g) && has_val(g$type)) add_fn_pkg(meta$guide_fn[[g$type]], meta$fn_package)
  }
  for (a in spec$annotations %||% list()) {
    if (identical(a$kind, "annotate")) {
      gn <- a$geom %||% "text"
      add_fn_pkg(meta$geom_by_name[[gn]]$fn, meta$fn_package)
    } else if (identical(a$kind, "fn")) {
      add_fn_pkg(meta$annotation_fn[[a$name %||% ""]], meta$fn_package)
    }
  }
  # 显著性标注依赖：括号走 ggsignif，文字走 ggpubr（生成器已按可用性退化）
  sig_marks <- spec$sigMarks %||% list()
  if (length(sig_marks)) {
    need_bracket <- any(vapply(sig_marks, function(m) identical(m$kind %||% "", "bracket"), logical(1)))
    need_text <- any(vapply(sig_marks, function(m) !identical(m$kind %||% "", "bracket"), logical(1)))
    if (need_bracket && .ggspec_has_pkg("ggsignif")) used <- c(used, "ggsignif")
    if (need_text && .ggspec_has_pkg("ggpubr")) used <- c(used, "ggpubr")
  }
  # 多重标度依赖 ggnewscale
  has_reset <- any(vapply(spec$layers %||% list(),
                          function(l) length(l$resetScale %||% character(0)) > 0, logical(1)))
  if (has_reset && .ggspec_has_pkg("ggnewscale")) used <- c(used, "ggnewscale")
  c("library(ggplot2)",
    vapply(setdiff(unique(used), "ggplot2"), function(p) paste0("library(", p, ")"), character(1))) |>
    unname()
}

# ggplot 级 aes 提升判定：单层，或多层 aes 完全一致且全部继承
# 只在「可见图层」之间判断：隐藏层不参与出图，也不应影响 aes 提升
.ggplot_aes <- function(layers) {
  layers <- Filter(function(l) !identical(l$visible, FALSE), layers)
  real <- Filter(function(l) !identical(l$inheritAes, FALSE), layers)
  if (!length(real)) return(NULL)
  first <- real[[1]]
  if (!length(first$aes %||% list())) return(NULL)
  if (length(layers) == 1) return(first$aes)
  for (l in layers) {
    if (identical(l$inheritAes, FALSE)) next
    la <- l$aes %||% list()
    if (!identical(lapply(la, function(x) x), lapply(first$aes, function(x) x))) return(NULL)
    if (setequal(names(la), names(first$aes))) next else return(NULL)
  }
  first$aes
}

# ---- 主入口 -----------------------------------------------------------------
# 返回 list(code, eval_code, warnings, packages)
# var_name/df_name：拼图模式下用 p1/df1 等独立命名
# include_data：是否包含数据赋值/加工行（拼图展示代码包含，eval 由环境注入）
# with_final：是否以变量名自身作为最后表达式（print 用）
spec_to_code <- function(spec, meta, state, var_name = "p", df_name = "df",
                         include_data = TRUE, with_final = TRUE, data_file = NULL) {
  warns <- character(0)
  spec <- spec %||% list()
  layers <- spec$layers %||% list()

  data_lines <- if (include_data) .data_lines(spec, state, df_name, data_file) else character(0)
  prep_errors <- as.character(attr(data_lines, "prepErrors") %||% character(0))
  if (length(prep_errors)) warns <- c(warns, prep_errors)

  g_aes <- .ggplot_aes(layers)
  plot_args <- df_name
  if (!is.null(g_aes)) {
    al <- .aes_line(g_aes)
    if (!is.null(al)) plot_args <- c(plot_args, al)
  }
  plot_line <- paste0(var_name, " <- ggplot(", paste(plot_args, collapse = ", "), ")")

  layer_lines <- character(0)
  for (i in seq_along(layers)) {
    l <- layers[[i]]
    # 图层显隐：visible = FALSE 的层不参与出图（但仍保留在 spec 里，方便随时恢复）。
    # 注意不能简单跳过，否则「ggplot() 提升的 aes」会引用到不存在的图层数据。
    if (identical(l$visible, FALSE)) next
    # 多重标度（ggnewscale）：该层之前插入 new_scale_*()，让后续图层重新开始一套标度。
    # 这是 ggnewscale 的特殊机制——它不是图层，而是「插在图层之间的标记」。
    rs <- .reset_scale_line(l$resetScale)
    if (!is.null(rs)) {
      layer_lines <- c(layer_lines, rs)
      warns <- c(warns, sprintf("图层 %d 使用了多重标度（%s），需要 ggnewscale 包",
                                i, paste(l$resetScale, collapse = "+")))
    }
    ll <- l
    # 已提升到 ggplot() 的 aes 从图层中去掉
    if (!is.null(g_aes)) {
      own <- l$aes %||% list()
      if (identical(lapply(own, function(x) x), lapply(g_aes, function(x) x))) ll$aes <- list()
    }
    lc <- .layer_call(ll, meta)
    if (nzchar(lc)) layer_lines <- c(layer_lines, lc)
  }
  # 全部隐藏（或原本没有图层）时输出占位层，保证 ggplot 链合法
  if (!length(layer_lines)) layer_lines <- c("geom_blank()")

  tail_lines <- character(0)
  for (sc in spec$scales %||% list()) {
    cc <- .scale_call(sc, meta)
    if (!is.null(cc$warn)) warns <- c(warns, cc$warn)
    else if (!is.null(cc$code)) tail_lines <- c(tail_lines, cc$code)
  }
  cc <- .coord_call(spec$coord, meta); if (!is.null(cc)) tail_lines <- c(tail_lines, cc)
  fc <- .facet_call(spec$facet, meta); if (!is.null(fc)) tail_lines <- c(tail_lines, fc)
  lc2 <- .labs_call(spec$labs);       if (!is.null(lc2)) tail_lines <- c(tail_lines, lc2)
  gc2 <- .guides_call(spec$guides, meta); if (!is.null(gc2)) tail_lines <- c(tail_lines, gc2)
  for (a in spec$annotations %||% list()) {
    ac <- tryCatch(.annotation_call(a, meta), error = function(e) {
      warns <<- c(warns, sprintf("注释生成失败: %s", conditionMessage(e))); NULL
    })
    if (!is.null(ac)) tail_lines <- c(tail_lines, ac)
  }
  tail_lines <- c(tail_lines, .theme_calls(spec$theme, meta))

  # 中文字体兜底：默认 sans 在 ragg 下会缺字（如「著」「注」直接不显示），
  # 因此当图形里存在中文文本、且用户没指定 base_family 时，自动补一个中文字体。
  cn_font <- .ggspec_cjk_font_line(spec, meta)
  if (!is.null(cn_font)) tail_lines <- c(tail_lines, cn_font)

  # 显著性标注（L3）：依赖 ggsignif / ggpubr，缺失时退化为 annotate("text")
  sig_marks <- spec$sigMarks %||% list()
  if (length(sig_marks)) {
    sig_lines <- tryCatch({
      d <- NULL
      if (!is.null(state)) {
        d <- tryCatch(ggspec_resolve_data(spec, state), error = function(e) NULL)
      }
      .ggspec_sig_lines(spec, sig_marks, d)
    }, error = function(e) {
      warns <<- c(warns, sprintf("显著性标注生成失败: %s", conditionMessage(e)))
      character(0)
    })
    tail_lines <- c(tail_lines, sig_lines)
  }

  # 组装（+ 链）：ggplot 行与图层/附加项同处一条链，行尾统一接 +
  chain <- c(plot_line, layer_lines, tail_lines)
  add_chain <- function(pre) {
    lines <- c(.package_lines(spec, meta), pre)
    for (i in seq_along(chain)) {
      sep <- if (i == length(chain)) "" else " +"
      indent <- if (i == 1) "" else "  "
      lines <- c(lines, paste0(indent, chain[i], sep))
    }
    if (with_final) c(lines, var_name) else lines
  }
  # 展示用：含数据加工行；求值用：跳过（df 由环境注入，已含加工结果）
  lines_display <- add_chain(data_lines)
  lines_eval <- add_chain(character(0))

  code <- paste(lines_display, collapse = "\n")
  eval_code <- paste(lines_eval, collapse = "\n")
  Encoding(code) <- "UTF-8"; Encoding(eval_code) <- "UTF-8"
  list(code = code, eval_code = eval_code, warnings = warns,
       prepErrors = prep_errors,
       packages = .package_lines(spec, meta))
}

# ---- 拼图（patchwork）代码生成 -----------------------------------------------
# combine spec: {active, slots:[{pin, op}], layout:{...}, annotation:{...}}
# 逐槽位调用 spec_to_code 生成独立图元代码（p1/df1 命名），再以 patchwork 组合。
# 返回 list(code, eval_code, warnings, env_list)
ggspec_compose_code <- function(combine, meta, state) {
  slots <- combine$slots %||% list()
  if (!length(slots)) stop("拼图未选择图库槽位")
  # 拼图依赖 patchwork；若用户在「扩展管理」里关掉了它，明确提示而不是产出跑不了的代码
  if (!ext_is_enabled("patchwork")) {
    stop("patchwork 扩展已在「高级 → 扩展管理」中关闭，无法生成拼图")
  }
  if (!requireNamespace("patchwork", quietly = TRUE)) stop("patchwork 未安装，无法拼图")
  warns <- character(0)
  pkgs <- c("ggplot2", "patchwork")
  chunks_display <- character(0)
  chunks_eval <- character(0)
  env_list <- list()
  plot_names <- character(0)
  used_ops <- character(0)   # 与 plot_names 一一对应（op 属于「它前面那个槽位」的语义：见前端 PinPanel）

  for (i in seq_along(slots)) {
    sl <- slots[[i]]
    pid <- sl$pin %||% ""
    # 代码图槽位：用 local({ ... }) 求值出 ggplot 对象，再参与 patchwork
    it <- tryCatch(state$pin_store$list_full()[[pid]], error = function(e) NULL)
    if (!is.null(it) && identical(as.character(it$type %||% "spec"), "code")) {
      mode <- as.character((it$data %||% list())$mode %||% "none")
      code_txt <- as.character((it$code %||% list())$text %||% "")
      if (identical(mode, "snapshot")) {
        warns <- c(warns, sprintf("槽位 %d (%s) 是带数据快照的代码图，暂不支持拼图，已跳过", i, pid))
        next
      }
      if (!nzchar(trimws(code_txt))) {
        warns <- c(warns, sprintf("槽位 %d (%s) 代码为空，已跳过", i, pid))
        next
      }
      pn <- sprintf("p%d", length(plot_names) + 1L)
      label <- state$pin_store$label(pid) %||% pid
      wrapped <- sprintf("%s <- local({\n%s\n})", pn, code_txt)
      chunks_display <- c(chunks_display, sprintf("# ---- %s (%s) ----", label, pn), wrapped, "")
      chunks_eval <- c(chunks_eval, sprintf("# ---- %s (%s) ----", label, pn), wrapped, "")
      plot_names <- c(plot_names, pn)
      used_ops <- c(used_ops, as.character(sl$op %||% "+"))
      next
    }
    spec_json <- state$pin_store$get(pid)
    if (is.null(spec_json)) {
      warns <- c(warns, sprintf("槽位 %d 引用的图库项目 %s 不存在，已跳过", i, pid))
      next
    }
    pin_spec <- tryCatch(jsonlite::fromJSON(spec_json, simplifyVector = FALSE),
                         error = function(e) NULL)
    if (is.null(pin_spec) || !length(pin_spec$layers %||% list())) {
      warns <- c(warns, sprintf("槽位 %d (%s) 没有可用图层，已跳过", i, pid))
      next
    }
    pn <- sprintf("p%d", length(plot_names) + 1L)
    dn <- sprintf("df%d", length(plot_names) + 1L)
    data_df <- ggspec_resolve_data(pin_spec, state)
    env_list[[dn]] <- data_df

    gen <- spec_to_code(pin_spec, meta, state, var_name = pn, df_name = dn,
                        include_data = FALSE, with_final = FALSE)
    warns <- c(warns, gen$warnings)
    # gen$packages 是 "library(pkg)" 文本；这里要的是包名，否则会生成 library(library(pkg))
    gen_pkgs <- sub("^library\\((.*)\\)$", "\\1", gen$packages %||% character(0))
    pkgs <- union(pkgs, gen_pkgs)
    # 每个子图的代码顶部会重复 library()；统一提到最外层，子图块里去掉
    gen_lines <- strsplit(gen$code, "\n", fixed = TRUE)[[1]]
    gen_lines <- gen_lines[!grepl("^library\\(", gen_lines)]
    gen_code <- paste(gen_lines, collapse = "\n")
    label <- state$pin_store$label(pid) %||% pid
    chunks_display <- c(chunks_display,
                        sprintf("# ---- %s (%s) ----", label, pn),
                        .data_lines(pin_spec, state, dn),
                        "",
                        gen_code,
                        "")
    chunks_eval <- c(chunks_eval,
                     sprintf("# ---- %s (%s) ----", label, pn),
                     gen_code,
                     "")
    plot_names <- c(plot_names, pn)
    used_ops <- c(used_ops, as.character(sl$op %||% "+"))
  }
  if (!length(plot_names)) stop("拼图槽位为空：先在画布上点「存入图库」")

  # 组合表达式：相邻槽位之间的运算符（+ / | / -）
  # 前端把运算符存在「后一个槽位」上（PinPanel 用 slots[i+1].op 显示 i 与 i+1 之间的符号），
  # 因此这里取 used_ops[j] 而不是 used_ops[j-1]；used_ops 只收集成功解析的槽位，避免缺槽错位。
  expr <- plot_names[1]
  for (j in seq_along(plot_names)) {
    if (j == 1) next
    op <- if (length(used_ops) >= j) used_ops[j] else "+"
    if (!op %in% c("+", "|", "-")) op <- "+"
    expr <- paste(expr, op, plot_names[j])
  }
  expr <- paste0("(", expr, ")")

  # plot_layout 参数
  lo <- (combine$layout %||% list())
  largs <- list()
  if (has_val(lo$ncol)) largs[["ncol"]] <- .enc(lo$ncol)
  if (has_val(lo$nrow)) largs[["nrow"]] <- .enc(lo$nrow)
  if (has_val(lo$widths)) largs[["widths"]] <- .enc(lo$widths)
  if (has_val(lo$heights)) largs[["heights"]] <- .enc(lo$heights)
  if (has_val(lo$guides)) largs[["guides"]] <- .enc(lo$guides)
  if (isTRUE(lo$byrow)) largs[["byrow"]] <- "TRUE"
  if (has_val(lo$design)) largs[["design"]] <- .enc(lo$design)
  if (length(largs)) {
    expr <- paste0(expr, " + plot_layout(", .args_line(largs), ")")
  }

  # plot_annotation
  an <- (combine$annotation %||% list())
  aargs <- list()
  for (nm in c("title", "subtitle", "caption", "tag")) {
    if (has_val(an[[nm]])) aargs[[nm]] <- .enc(an[[nm]])
  }
  if (has_val(an$tag_levels)) aargs[["tag_levels"]] <- .enc(an$tag_levels)

  # 标注样式：plot_annotation(theme = theme(...))
  # 只作用于标注层（标题/副标题/注释/标签），不会改变各子图内部的字号。
  sty <- (an$style %||% list())
  .sty_el <- function(kind, args) {
    if (!length(args)) return(NULL)
    sprintf("element_text(%s)", paste(args, collapse = ", "))
  }
  tparts <- character(0)
  add_el <- function(elem, size, bold, color) {
    a <- character(0)
    if (has_val(size)) a <- c(a, sprintf("size = %s", as.numeric(size)))
    if (isTRUE(bold)) a <- c(a, "face = \"bold\"")
    if (has_val(color)) a <- c(a, sprintf("colour = \"%s\"", color))
    e <- .sty_el(elem, a)
    if (!is.null(e)) tparts <<- c(tparts, sprintf("%s = %s", elem, e))
  }
  add_el("plot.title",    sty$title_size,    sty$title_bold,    sty$title_color)
  add_el("plot.subtitle", sty$subtitle_size, NULL,              sty$subtitle_color)
  add_el("plot.caption",  sty$caption_size,  NULL,              sty$caption_color)
  add_el("plot.tag",      sty$tag_size,      sty$tag_bold,      sty$tag_color)
  if (has_val(sty$family)) {
    tparts <- c(tparts, sprintf("text = element_text(family = \"%s\")", sty$family))
  }
  if (length(tparts)) {
    aargs[["theme"]] <- sprintf("theme(%s)", paste(tparts, collapse = ", "))
  }

  if (length(aargs)) {
    # aargs 的值已经是可直接输出的 R 表达式（.enc 负责加引号，theme() 本身就是表达式），
    # 因此统一交给 .args_line 拼接即可。
    expr <- paste0(expr, " + plot_annotation(", .args_line(aargs), ")")
  }

  # 收集图例时 guides 参数一起给 plot_layout —— patchwork 支持 guides="collect"
  pkg_lines <- c("library(ggplot2)",
                 vapply(setdiff(unique(pkgs), "ggplot2"),
                        function(pk) paste0("library(", pk, ")"), character(1))) |> unname()

  code <- paste(c(pkg_lines, chunks_display, paste0("p <- ", expr), "p"), collapse = "\n")
  eval_code <- paste(c(pkg_lines, chunks_eval, paste0("p <- ", expr), "p"), collapse = "\n")
  Encoding(code) <- "UTF-8"; Encoding(eval_code) <- "UTF-8"
  list(code = code, eval_code = eval_code, warnings = warns, env_list = env_list)
}

# ---- meta 查找表构建（一次） -------------------------------------------------
meta_build_lookup <- function(meta) {
  meta$geom_by_name <- setNames(lapply(meta$geoms, function(g) g), vapply(meta$geoms, function(g) g$name, ""))
  meta$position_fn <- setNames(vapply(meta$positions, function(p) p$fn, ""), vapply(meta$positions, function(p) p$name, ""))
  meta$scale_fn <- list()
  for (s in meta$scales) meta$scale_fn[[paste0(s$aes, "|", s$type)]] <- s$fn
  meta$coord_fn <- setNames(vapply(meta$coords, function(c) c$fn, ""), vapply(meta$coords, function(c) c$name, ""))
  meta$guide_fn <- setNames(vapply(meta$guides, function(g) g$fn, ""), vapply(meta$guides, function(g) g$name, ""))
  meta$theme_by_name <- setNames(lapply(meta$themes, function(t) t), vapply(meta$themes, function(t) t$name, ""))
  meta$annotation_fn <- setNames(vapply(meta$annotations, function(a) a$fn, ""), vapply(meta$annotations, function(a) a$name, ""))
  # 函数 -> 包
  fp <- list()
  for (g in meta$geoms) fp[[g$fn]] <- g$package %||% "ggplot2"
  for (s in meta$scales) fp[[s$fn]] <- s$package %||% "ggplot2"
  for (t in meta$themes) fp[[t$fn]] <- t$package %||% "ggplot2"
  for (g in meta$guides) fp[[g$fn]] <- g$package %||% "ggplot2"
  for (st in meta$stats) fp[[st$fn]] <- "ggplot2"
  for (a in meta$annotations) fp[[a$fn]] <- a$package %||% "ggplot2"
  for (p in meta$positions) fp[[p$fn]] <- "ggplot2"
  for (cc in meta$coords) fp[[cc$fn]] <- "ggplot2"
  meta$fn_package <- fp
  meta
}
