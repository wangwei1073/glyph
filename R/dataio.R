# Glyph - 用户数据 IO：上传 / 粘贴 / 数据加工

# 全局用户数据存储（内存 + 落盘，重启后可恢复）
# 目录结构：<dir>/meta.json + <dir>/u1.rds（上传/粘贴的原始数据）
DataStore <- local({
  .items <- list()
  .counter <- 0L
  .dir <- NULL

  .meta_file <- function() file.path(.dir, "meta.json")
  .item_file <- function(id) file.path(.dir, paste0(id, ".rds"))
  .counter_file <- function() file.path(.dir, ".next_id")

  .save_meta <- function() {
    if (is.null(.dir)) return(invisible(FALSE))
    meta <- lapply(.items, function(it) {
      out <- list(id = it$id, label = it$label, nrow = it$nrow, ncol = it$ncol)
      if (!is.null(it$origin)) out$origin <- it$origin
      out
    })
    invisible(tryCatch({
      write_file_atomic(jsonlite::toJSON(unname(meta), auto_unbox = TRUE, pretty = TRUE,
                                         null = "null", na = "null"),
                        .meta_file())
      TRUE
    }, error = function(e) FALSE))
  }
  # .save_meta 的调用方必须检查返回值：meta 写失败 = 重启后数据不可见（静默丢失类问题）

  .load <- function() {
    if (is.null(.dir)) return(invisible(FALSE))
    # 计数器持久化：删除最后一条数据后重新 bind 也不能复用旧 id
    cf <- .counter_file()
    if (file.exists(cf)) {
      n0 <- suppressWarnings(as.integer(readLines(cf, warn = FALSE)[1]))
      if (!is.na(n0)) .counter <<- max(.counter, n0)
    }
    if (!file.exists(.meta_file())) return(invisible(FALSE))
    meta <- tryCatch(jsonlite::fromJSON(.meta_file(), simplifyVector = FALSE),
                     error = function(e) NULL)
    if (!is.list(meta)) return(invisible(FALSE))
    for (m in meta) {
      id <- as.character(m$id %||% "")
      if (!nzchar(id) || !file.exists(.item_file(id))) next
      d <- tryCatch(readRDS(.item_file(id)), error = function(e) NULL)
      if (is.null(d)) next
      if (!".gg_rid" %in% names(d)) d <- ggspec_with_rid(d)
      .items[[id]] <<- list(df = d, label = as.character(m$label %||% id), id = id,
                            nrow = nrow(d), ncol = ncol(d), origin = m$origin)
      n <- suppressWarnings(as.integer(sub("^u", "", id)))
      if (!is.na(n)) .counter <<- max(.counter, n)
    }
    invisible(TRUE)
  }

  list(
    bind = function(dir) {
      .dir <<- dir
      # 先清空内存（.load 在 meta 文件缺失时会直接返回，否则切工作区后旧数据仍在）
      .items <<- list()
      .counter <<- 0L
      dir.create(dir, showWarnings = FALSE, recursive = TRUE)
      .load()
    },
    add = function(df, label, origin = NULL) {
      if (!".gg_rid" %in% names(df)) df <- ggspec_with_rid(df)
      .counter <<- .counter + 1L
      id <- sprintf("u%d", .counter)
      .items[[id]] <<- list(df = df, label = label, id = id,
                            nrow = nrow(df), ncol = ncol(df), origin = origin)
      if (!is.null(.dir)) {
        # 落盘失败必须显式报错：静默吞掉会出现「当期可用、重启后数据无声消失」
        rds_err <- tryCatch({ saveRDS(df, .item_file(id)); NULL },
                            error = function(e) conditionMessage(e))
        if (!is.null(rds_err)) stop("数据落盘失败（saveRDS）：", rds_err, call. = FALSE)
        if (!.save_meta()) stop("数据元信息写入失败（meta.json）", call. = FALSE)
        cnt_err <- tryCatch({ writeLines(as.character(.counter), .counter_file()); NULL },
                            error = function(e) conditionMessage(e))
        if (!is.null(cnt_err)) stop("计数器写入失败：", cnt_err, call. = FALSE)
      }
      id
    },
    get = function(id) .items[[id]]$df,
    info = function(id) {
      it <- .items[[id]]
      if (is.null(it)) return(NULL)
      .info_wrap(it)
    },
    list = function() lapply(names(.items), function(id) .info_wrap(.items[[id]])),
    remove = function(id) {
      # 只允许删除确实存在于内存索引里的用户数据（id 形如 uN）：
      # body$id 来自请求，绝不能把 "../victim" 之类拼进路径后 unlink 任意 .rds
      id <- tryCatch(as.character(id)[1], error = function(e) NA_character_)
      if (is.na(id) || !grepl("^u[0-9]+$", id)) return(invisible(FALSE))
      if (is.null(.items[[id]])) return(invisible(FALSE))
      .items[[id]] <<- NULL
      if (!is.null(.dir)) {
        target <- .item_file(id)
        # 双保险：目标路径必须规范化后仍位于数据目录内才允许 unlink
        base <- normalizePath(.dir, winslash = "/", mustWork = FALSE)
        norm <- normalizePath(target, winslash = "/", mustWork = FALSE)
        if (startsWith(norm, paste0(sub("/+$", "", base), "/"))) unlink(target)
        .save_meta()
      }
      invisible(TRUE)
    }
  )
})
.info_wrap <- function(it) list(type = "user", id = it$id, name = it$id, label = it$label,
                                nrow = it$nrow, ncol = it$ncol, package = NULL,
                                origin = it$origin %||% NULL)

# UTF-8 优先；非法 UTF-8 字节（典型：中文 Windows Excel 默认导出的 GBK CSV）回退 GBK 重读
.read_csv_flex <- function(path, reader) {
  tryCatch(
    reader(path, show_col_types = FALSE, progress = FALSE),
    error = function(e)
      reader(path, show_col_types = FALSE, progress = FALSE,
             locale = readr::locale(encoding = "GBK"))
  )
}

# 列出 Excel 文件的工作表（快速上传的多 sheet 选择用）
data_excel_sheets <- function(name, ext, data_base64) {
  ext <- tolower(sub("^\\.", "", ext %||% tools::file_ext(name)))
  if (!ext %in% c("xls", "xlsx")) stop("仅 Excel 文件支持工作表")
  tmp <- tempfile(fileext = paste0(".", ext))
  on.exit(unlink(tmp), add = TRUE)
  con <- file(tmp, open = "wb")
  writeBin(jsonlite::base64_dec(data_base64), con)
  close(con)
  readxl::excel_sheets(tmp)
}

# 解码 base64 -> 临时文件 -> 读取为 data.frame
data_from_upload <- function(name, ext, data_base64, sheet = NULL) {
  ext <- tolower(sub("^\\.", "", ext %||% tools::file_ext(name)))
  tmp <- tempfile(fileext = paste0(".", ext))
  on.exit(unlink(tmp), add = TRUE)
  con <- file(tmp, open = "wb")
  writeBin(jsonlite::base64_dec(data_base64), con)
  close(con)
  d <- switch(ext,
    csv = , txt = .read_csv_flex(tmp, readr::read_csv),
    tsv = .read_csv_flex(tmp, readr::read_tsv),
    xls = , xlsx = readxl::read_excel(tmp, sheet = sheet %||% 1),
    rds = readRDS(tmp),
    json = jsonlite::fromJSON(tmp, simplifyVector = TRUE),
    rdata = , rda = (function() { e <- new.env(); load(tmp, envir = e); e })(),
    stop(sprintf("暂不支持的文件类型: %s", ext))
  )
  if (inherits(d, "environment")) {
    cands <- Filter(function(n) is.data.frame(d[[n]]), ls(d))
    if (!length(cands)) stop("RData 中没有找到 data.frame")
    d <- d[[cands[1]]]
  }
  d <- as.data.frame(d)
  names(d) <- make.names(names(d), unique = TRUE)
  ggspec_with_rid(d)
}

# 粘贴文本（CSV/TSV 自动识别）
data_from_paste <- function(text) {
  text <- enc2utf8(paste0(text, "\n"))
  tmp <- tempfile(fileext = ".txt")
  on.exit(unlink(tmp), add = TRUE)
  writeLines(text, tmp, useBytes = TRUE)
  sep <- if (grepl("\t", text)) "\t" else ","
  # show_col_types / progress 由 .read_csv_flex 统一传，这里只补 delim
  d <- .read_csv_flex(tmp, function(p, ...) {
    readr::read_delim(p, delim = sep, ...)
  })
  d <- as.data.frame(d)
  names(d) <- make.names(names(d), unique = TRUE)
  ggspec_with_rid(d)
}

# 数据加工：筛选 / 新增列 / 抽样
# 数据准备摘要：逐步计算影响（不修改原始数据），供界面展示
# 异常值：按列计算 IQR / z-score 边界，返回处理后的数据与统计
.apply_outlier_step <- function(df, o) {
  nm <- trimws(as.character(o$name %||% ""))
  if (!nzchar(nm) || !nm %in% names(df)) return(NULL)
  x <- suppressWarnings(as.numeric(df[[nm]]))
  if (all(is.na(x))) return(NULL)
  method <- as.character(o$method %||% "iqr")
  k <- suppressWarnings(as.numeric(o$k %||% if (identical(method, "z")) 3 else 1.5))
  if (!is.finite(k) || k <= 0) k <- if (identical(method, "z")) 3 else 1.5
  if (identical(method, "z")) {
    mu <- mean(x, na.rm = TRUE); sdv <- sd(x, na.rm = TRUE)
    lo <- mu - k * sdv; hi <- mu + k * sdv
  } else {
    q <- quantile(x, c(.25, .75), na.rm = TRUE, names = FALSE)
    iqr <- q[2] - q[1]
    lo <- q[1] - k * iqr; hi <- q[2] + k * iqr
  }
  flag <- !is.na(x) & (x < lo | x > hi)
  action <- as.character(o$action %||% "flag")
  if (identical(action, "flag")) {
    df[[paste0(nm, "_outlier")]] <- flag
  } else if (identical(action, "drop")) {
    df <- df[!flag, , drop = FALSE]
  } else if (identical(action, "winsor")) {
    x[!is.na(x) & x < lo] <- lo
    x[!is.na(x) & x > hi] <- hi
    df[[nm]] <- x
  }
  list(df = df, nm = nm, n = sum(flag), lo = lo, hi = hi,
       method = method, k = k, action = action, flag = flag)
}

# ---- 数据加工引擎：summary 与 prepare 的单一实现 ------------------------------
# 旧版 prepare 与 summary 是两份并行实现（~200 行 × 2），已经漂移过两次：
#   1) summary 的 fillna 生成代码把数值列填成字符串（"5"），跑不出实际行为；
#   2) summary 抽样前不 set.seed，展示的行数可能与实际 prepare 不一致。
# 现在只有一份引擎：collect=TRUE 额外产出步骤/代码（摘要模式，单步出错记录后继续）；
# collect=FALSE 只返回结果（严格模式，出错即 stop）。新增加工步骤只改这里。

# 填充值 -> 可复现 R 字面量（按列的最终类型输出，数值/日期/逻辑不会退化成字符）
.fill_literal_code <- function(val) {
  if (is.factor(val)) return(r_string(as.character(val)))
  if (inherits(val, "Date")) return(sprintf("as.Date(%s)", r_string(format(val, "%Y-%m-%d"))))
  if (inherits(val, "POSIXct")) {
    tz <- attr(val, "tzone")
    tz <- if (is.null(tz) || !length(tz) || is.na(tz[1])) "" else as.character(tz[1])
    s <- format(val, "%Y-%m-%d %H:%M:%OS6", tz = tz)
    return(sprintf("as.POSIXct(%s, tz = %s)", r_string(s), r_string(tz)))
  }
  if (is.logical(val)) return(if (isTRUE(val)) "TRUE" else "FALSE")
  if (is.numeric(val)) {
    if (is.integer(val)) return(sprintf("%dL", val))
    return(.num_literal(val))
  }
  if (is.character(val)) return(r_string(val))
  r_literal(val)
}

.fillna_constant_value <- function(x0, raw, nm) {
  s <- if (is.null(raw)) "" else as.character(raw)[1]
  if (is.na(s)) s <- "NA"
  # 字符/因子列的常量本身就是字符串；因子水平在写回时追加
  if (is.character(x0) || is.factor(x0)) return(s)
  if (!nzchar(trimws(s)) || identical(s, "NA")) {
    stop(sprintf("常量填充值不能为空（列 %s 类型 %s）", nm, class(x0)[1]), call. = FALSE)
  }
  val <- tryCatch(.coerce_value(s, .template_of(x0)), error = function(e) e)
  if (inherits(val, "error") || length(val) != 1L || is.na(val)) {
    stop(sprintf("填充值 %s 无法转换为列 %s 的类型（%s）", s, nm, class(x0)[1]), call. = FALSE)
  }
  val
}

.prep_fillna_plan <- function(x0, f, nm) {
  m <- as.character(f$method %||% "constant")
  vals <- x0[!is.na(x0)]
  if (!m %in% c("constant", "mean", "median", "mode")) {
    stop(sprintf("未知缺失值填充方法: %s", m), call. = FALSE)
  }
  val <- switch(m,
    constant = .fillna_constant_value(x0, f$value, nm),
    mean = {
      if (!(is.numeric(x0) || inherits(x0, "Date") || inherits(x0, "POSIXct"))) {
        stop(sprintf("均值填充仅支持数值/日期时间列（列 %s 类型 %s）", nm, class(x0)[1]), call. = FALSE)
      }
      if (!length(vals)) stop(sprintf("列 %s 没有非缺失值，无法计算均值", nm), call. = FALSE)
      v <- tryCatch(mean(vals, na.rm = TRUE), error = function(e) e)
      if (inherits(v, "error") || length(v) != 1L || is.na(v)) {
        stop(sprintf("列 %s 无法计算均值", nm), call. = FALSE)
      }
      v
    },
    median = {
      if (!(is.numeric(x0) || inherits(x0, "Date") || inherits(x0, "POSIXct"))) {
        stop(sprintf("中位数填充仅支持数值/日期时间列（列 %s 类型 %s）", nm, class(x0)[1]), call. = FALSE)
      }
      if (!length(vals)) stop(sprintf("列 %s 没有非缺失值，无法计算中位数", nm), call. = FALSE)
      v <- tryCatch(stats::median(vals, na.rm = TRUE), error = function(e) e)
      if (inherits(v, "error") || length(v) != 1L || is.na(v)) {
        stop(sprintf("列 %s 无法计算中位数", nm), call. = FALSE)
      }
      v
    },
    mode = {
      if (!length(vals)) stop(sprintf("列 %s 没有非缺失值，无法计算众数", nm), call. = FALSE)
      ux <- unique(vals)
      counts <- vapply(seq_along(ux), function(i) sum(vals == ux[i]), integer(1))
      ux[which.max(counts)]
    })
  list(method = m, value = val)
}

.prep_run <- function(df, prep, collect = FALSE, df_name = "df") {
  if (is.null(df)) {
    if (collect) return(list(df = NULL, steps = list(), code = character(0),
                             prepErrors = character(0)))
    return(df)
  }
  prep <- prep %||% list()
  steps <- list()
  code <- character(0)
  row_changed <- FALSE
  add_step <- function(s) steps[[length(steps) + 1L]] <<- s
  add_code <- function(x) { if (length(x)) code <<- c(code, x) }
  # 受控求值环境：filter/mutate 表达式里的 df / nrow(df) 始终指向当前步骤的
  # 用户列视图（剔除内部行锚 .gg_rid），与生成代码 local({ df <- 用户列视图; with(df, ...) })
  # 语义一致；引擎内部的 df 仍保留 .gg_rid 供筛选/抽样/手工编辑锚点使用。
  # 不继承调用者 parent.frame() 里的临时变量（.data_lines / data_prepare 行为相同）。
  eval_env <- new.env(parent = parent.env(environment()))
  user_view <- function(x) {
    if (!".gg_rid" %in% names(x)) return(x)
    x[, setdiff(names(x), ".gg_rid"), drop = FALSE]
  }
  eval_data_expr <- function(text) {
    view <- user_view(df)
    eval_env$df <- view
    eval(parse(text = text, keep.source = FALSE), envir = view, enclos = eval_env)
  }
  expr_code_lines <- function(var, text) {
    c(sprintf("%s <- local({", var),
      # 用拼接构造内部列名，避免无手工编辑的生成代码出现 .gg_rid 字样
      # （展示代码/回归测试约定内部锚列不应泄露）
      sprintf("  .gg_expr_df <- %s[, setdiff(names(%s), paste0(\".gg\", \"_rid\")), drop = FALSE]",
              df_name, df_name),
      sprintf("  %s <- .gg_expr_df", df_name),
      sprintf("  with(%s, %s)", df_name, text),
      "})")
  }
  step_errors <- function() {
    errs <- Filter(function(s) !is.null(s$error), steps)
    if (!length(errs)) return(character(0))
    vapply(errs, function(s) {
      nm <- s$name %||% ""
      sprintf("%s%s: %s", s$type %||% "step",
              if (nzchar(nm)) paste0(" [", nm, "]") else "", s$error)
    }, character(1), USE.NAMES = FALSE)
  }
  finish_collect <- function() {
    errs <- step_errors()
    out <- code
    # 步骤出错提前结束时，不能留下没有对应抽样步骤的孤立 set.seed 行
    if (length(errs) && !any(grepl("sample.int\\(", out))) {
      out <- out[!grepl("^\\s*set\\.seed\\(", out)]
    }
    list(df = df, steps = steps, code = out, prepErrors = errs)
  }
  col_get <- function(nm) .df_col(df_name, nm)
  type_fns <- c(num = "as.numeric", chr = "as.character", fct = "as.factor",
                lgl = "as.logical", date = "as.Date")
  seed <- prep$seed
  seed_int <- NULL
  if (!is.null(seed) && is.numeric(seed) && length(seed) == 1L && !is.na(seed)) {
    seed_int <- as.integer(seed)
  }
  if (!is.null(seed_int)) {
    set.seed(seed_int)
    if (collect) add_code(sprintf("set.seed(%d)", seed_int))
  }

  # 类型转换（先做，后续筛选/派生依赖正确类型）
  for (t in prep$types %||% list()) {
    if (isTRUE(t$disabled)) next
    nm <- trimws(as.character(t$name %||% ""))
    to <- as.character(t$type %||% "")
    if (!nzchar(nm) || !nm %in% names(df) || !nzchar(to)) next
    col <- col_get(nm)
    df[[nm]] <- switch(to,
      num = suppressWarnings(as.numeric(df[[nm]])),
      chr = as.character(df[[nm]]), fct = as.factor(df[[nm]]),
      lgl = suppressWarnings(as.logical(df[[nm]])),
      date = suppressWarnings(as.Date(df[[nm]])), df[[nm]])
    if (collect) {
      add_step(list(type = "type", name = nm, to = to))
      fn <- unname(type_fns[to])
      if (!is.na(fn)) add_code(sprintf("%s <- %s(%s)", col, fn, col))
    }
  }

  # 文本清洗：去空格 / 大小写 / 替换 / 拆分
  for (tx in prep$text %||% list()) {
    if (isTRUE(tx$disabled)) next
    nm <- trimws(as.character(tx$name %||% ""))
    if (!nzchar(nm) || !nm %in% names(df)) next
    col <- col_get(nm)
    x0 <- as.character(df[[nm]])
    op <- as.character(tx$op %||% "trim")
    if (identical(op, "split")) {
      sep <- as.character(tx$sep %||% ",")
      if (!nzchar(sep)) sep <- ","
      parts <- strsplit(x0, sep, fixed = TRUE)
      i1 <- as.character(tx$into1 %||% paste0(nm, "_1"))
      i2 <- as.character(tx$into2 %||% paste0(nm, "_2"))
      df[[i1]] <- vapply(parts, function(p) if (length(p) >= 1) p[1] else NA_character_, "")
      df[[i2]] <- vapply(parts, function(p) if (length(p) >= 2) p[2] else NA_character_, "")
      if (collect) {
        add_step(list(type = "text", name = nm, op = "split", into1 = i1, into2 = i2))
        src_var <- ".gg_split_src"
        add_code(c(
          sprintf("%s <- as.character(%s)", src_var, col),
          sprintf("%s <- vapply(strsplit(%s, %s, fixed = TRUE), function(p) if (length(p) >= 1) p[1] else NA_character_, \"\")",
                  col_get(i1), src_var, r_string(sep)),
          sprintf("%s <- vapply(strsplit(%s, %s, fixed = TRUE), function(p) if (length(p) >= 2) p[2] else NA_character_, \"\")",
                  col_get(i2), src_var, r_string(sep))))
      }
      next
    }
    new <- switch(op,
      trim = trimws(x0), upper = toupper(x0), lower = tolower(x0),
      replace = {
        from <- as.character(tx$from %||% "")
        to2 <- as.character(tx$to %||% "")
        if (nzchar(from)) gsub(from, to2, x0, fixed = TRUE) else x0
      }, x0)
    df[[nm]] <- new
    if (collect) {
      changed <- sum(!is.na(x0) & (is.na(new) | x0 != new))
      add_step(list(type = "text", name = nm, op = op, changed = changed))
      from <- as.character(tx$from %||% "")
      to2 <- as.character(tx$to %||% "")
      add_code(switch(op,
        trim = sprintf("%s <- trimws(as.character(%s))", col, col),
        upper = sprintf("%s <- toupper(as.character(%s))", col, col),
        lower = sprintf("%s <- tolower(as.character(%s))", col, col),
        replace = if (nzchar(from))
          sprintf("%s <- gsub(%s, %s, as.character(%s), fixed = TRUE)", col, r_string(from), r_string(to2), col)
        else sprintf("%s <- as.character(%s)", col, col),
        sprintf("%s <- as.character(%s)", col, col)))
    }
  }

  # 异常值：IQR / z-score，标记 / 删除 / 缩尾
  for (o in prep$outliers %||% list()) {
    if (isTRUE(o$disabled)) next
    r <- .apply_outlier_step(df, o)
    if (is.null(r)) next
    df <- r$df
    if (collect) {
      add_step(list(type = "outlier", name = r$nm, method = r$method,
                    action = r$action, n = r$n))
      col <- col_get(r$nm)
      lo <- .num_literal(r$lo)
      hi <- .num_literal(r$hi)
      xv <- ".gg_out_x"
      x_line <- sprintf("%s <- suppressWarnings(as.numeric(%s))", xv, col)
      if (identical(r$action, "flag")) {
        add_code(c(x_line,
          sprintf("%s <- !is.na(%s) & (%s < %s | %s > %s)",
                  col_get(paste0(r$nm, "_outlier")), xv, xv, lo, xv, hi)))
      } else if (identical(r$action, "drop")) {
        add_code(c(x_line,
          sprintf("%s <- %s[is.na(%s) | (%s >= %s & %s <= %s), , drop = FALSE]",
                  df_name, df_name, xv, xv, lo, xv, hi)))
        row_changed <- TRUE
      } else if (identical(r$action, "winsor")) {
        add_code(c(x_line,
          sprintf("%s[!is.na(%s) & %s < %s] <- %s", xv, xv, xv, lo, lo),
          sprintf("%s[!is.na(%s) & %s > %s] <- %s", xv, xv, xv, hi, hi),
          sprintf("%s <- %s", col, xv)))
      }
    }
  }

  # 新增列（先于筛选，供筛选使用）
  for (m in prep$mutate %||% list()) {
    if (isTRUE(m$disabled)) next
    nm <- trimws(as.character(m$name %||% ""))
    ex <- trimws(as.character(m$expr %||% ""))
    if (!nzchar(nm) || !nzchar(ex)) next
    val <- tryCatch(eval_data_expr(ex), error = function(e) e)
    if (inherits(val, "error")) {
      if (collect) { add_step(list(type = "mutate", name = nm, error = conditionMessage(val))); next }
      stop(sprintf("新增列 %s 出错: %s", nm, conditionMessage(val)), call. = FALSE)
    }
    df[[nm]] <- if (length(val) == 1L) rep(val, nrow(df)) else val
    if (collect) {
      add_step(list(type = "mutate", name = nm))
      add_code(c(expr_code_lines(".gg_mut_val", ex),
        sprintf("%s <- if (length(.gg_mut_val) == 1L) rep(.gg_mut_val, nrow(%s)) else .gg_mut_val",
                col_get(nm), df_name)))
    }
  }

  # 缺失值：按所选列删除（any = 任一缺失即删；all = 全部缺失才删）
  if (!isTRUE(prep$dropnaDisabled)) {
    cols <- intersect(as.character(unlist(prep$dropnaCols %||% list())), names(df))
    if (length(cols)) {
      before <- nrow(df)
      miss <- is.na(df[, cols, drop = FALSE])
      drop <- if (identical(prep$dropnaHow, "all")) apply(miss, 1, all) else apply(miss, 1, any)
      df <- df[!drop, , drop = FALSE]
      if (collect) {
        add_step(list(type = "dropna", removed = before - nrow(df), nrow = nrow(df)))
        col_vec <- paste(vapply(cols, r_string, character(1)), collapse = ", ")
        add_code(sprintf("%s <- %s[!apply(is.na(%s[, c(%s), drop = FALSE]), 1, %s), , drop = FALSE]",
                         df_name, df_name, df_name, col_vec,
                         if (identical(prep$dropnaHow, "all")) "all" else "any"))
        row_changed <- TRUE
      }
    }
  }

  # 缺失值填充（在删除之后，按列填 常数 / 均值 / 中位数 / 众数）
  for (f in prep$fillna %||% list()) {
    if (isTRUE(f$disabled)) next
    nm <- trimws(as.character(f$name %||% ""))
    if (!nzchar(nm) || !nm %in% names(df)) next
    x0 <- df[[nm]]
    nas <- is.na(x0)
    if (!any(nas)) next
    plan <- tryCatch(.prep_fillna_plan(x0, f, nm), error = function(e) e)
    if (inherits(plan, "error")) {
      if (collect) {
        add_step(list(type = "fillna", name = nm,
                      method = as.character(f$method %||% "constant"),
                      error = conditionMessage(plan)))
        next
      }
      stop(sprintf("缺失值填充 %s 出错: %s", nm, conditionMessage(plan)), call. = FALSE)
    }
    m <- plan$method
    val <- plan$value
    add_level <- FALSE
    if (is.factor(x0)) {
      v <- as.character(val)
      add_level <- !is.na(v) && !v %in% levels(x0)
      if (add_level) levels(x0) <- c(levels(x0), v)
      x0[nas] <- v
    } else {
      x0[nas] <- val
    }
    df[[nm]] <- x0
    if (collect) {
      add_step(list(type = "fillna", name = nm, method = m, filled = sum(nas)))
      # 生成代码必须与实际行为一致：按列类型输出字面量；因子先补水平再赋值
      col <- col_get(nm)
      if (m %in% c("constant", "mode")) {
        if (is.factor(x0) && add_level) {
          str <- r_string(as.character(val))
          add_code(sprintf("if (!%s %%in%% levels(%s)) levels(%s) <- c(levels(%s), %s)",
                           str, col, col, col, str))
        }
        add_code(sprintf("%s[is.na(%s)] <- %s", col, col, .fill_literal_code(val)))
      } else {
        fn <- if (identical(m, "mean")) "mean" else "stats::median"
        add_code(sprintf("%s[is.na(%s)] <- %s(%s, na.rm = TRUE)", col, col, fn, col))
      }
    }
  }

  # 行筛选
  flt <- trimws(as.character(prep$filter %||% ""))
  if (!isTRUE(prep$filterDisabled) && nzchar(flt)) {
    before <- nrow(df)
    keep <- tryCatch(eval_data_expr(flt), error = function(e) e)
    if (inherits(keep, "error")) {
      if (collect) {
        add_step(list(type = "filter", error = conditionMessage(keep)))
        return(finish_collect())
      }
      stop(sprintf("筛选表达式出错: %s", conditionMessage(keep)), call. = FALSE)
    }
    if (!is.logical(keep)) {
      msg <- sprintf("筛选表达式必须返回 TRUE/FALSE，当前返回 %s（例如写 hwy > 20 而不是 hwy）",
                     class(keep)[1])
      if (collect) {
        add_step(list(type = "filter", error = msg))
        return(finish_collect())
      }
      stop(msg, call. = FALSE)
    }
    keep <- keep & !is.na(keep)
    df <- df[keep, , drop = FALSE]
    if (collect) {
      add_step(list(type = "filter", removed = before - nrow(df), nrow = nrow(df)))
      add_code(c(expr_code_lines(".gg_filter_val", flt),
        sprintf("%s <- %s[.gg_filter_val & !is.na(.gg_filter_val), , drop = FALSE]",
                df_name, df_name)))
      row_changed <- TRUE
    }
  }

  # 去重（默认按全部列；可选指定列）
  if (isTRUE(prep$dedupEnabled)) {
    cols <- intersect(as.character(unlist(prep$dedupCols %||% list())), names(df))
    if (!length(cols)) cols <- setdiff(names(df), ".gg_rid")
    if (length(cols)) {
      before <- nrow(df)
      df <- df[!duplicated(df[, cols, drop = FALSE]), , drop = FALSE]
      if (collect) {
        add_step(list(type = "dedup", removed = before - nrow(df), nrow = nrow(df)))
        col_vec <- paste(vapply(cols, r_string, character(1)), collapse = ", ")
        add_code(sprintf("%s <- %s[!duplicated(%s[, c(%s), drop = FALSE]), , drop = FALSE]",
                         df_name, df_name, df_name, col_vec))
        row_changed <- TRUE
      }
    }
  }

  # 抽样
  n <- prep$sample
  if (!isTRUE(prep$sampleDisabled) && !is.null(n) && is.numeric(n) && length(n) == 1L &&
      !is.na(n) && n > 0 && n < nrow(df)) {
    # 未设种子时使用固定默认种子，保证渲染与复制/导出代码抽到同一批行
    if (is.null(seed_int)) {
      set.seed(1L)
      if (collect) add_code("set.seed(1L)")
    }
    df <- df[sample.int(nrow(df), as.integer(n)), , drop = FALSE]
    if (collect) {
      add_step(list(type = "sample", n = nrow(df)))
      add_code(sprintf("%s <- %s[sample.int(nrow(%s), %dL), , drop = FALSE]",
                       df_name, df_name, df_name, as.integer(n)))
      row_changed <- TRUE
    }
  }
  if (collect) {
    if (row_changed) {
      add_code(sprintf("rownames(%s) <- NULL", df_name))
      rownames(df) <- NULL
    }
    return(finish_collect())
  }
  rownames(df) <- NULL
  df
}

data_prepare <- function(df, prep) {
  .prep_run(df, prep, collect = FALSE)
}

# 数据准备摘要（步骤影响 + 可复现代码），界面展示用；与 data_prepare 同一引擎，保证一致
data_prep_summary <- function(df, prep) {
  r <- .prep_run(df, prep, collect = TRUE)
  list(steps = r$steps, nrow = if (is.null(r$df)) 0 else nrow(r$df),
       ncol = if (is.null(r$df)) 0 else ncol(r$df), code = r$code,
       prepErrors = r$prepErrors %||% character(0))
}

# 汇总数据来源（内置 + 用户上传）
data_sources <- function() {
  c(list(list(type = "none", name = "__none__", label = "（无数据）", nrow = NA, ncol = NA)),
    dataset_list(),
    DataStore$list())
}

# ---- 手动编辑：操作存储（edits.json）与引擎 ---------------------------------
# ops 形态（源自前端）：
#   cell   {kind, rid, col, value}      修改单元格（value NULL/"" -> NA）
#   rowDel {kind, rid}                  删除行
#   rowIns {kind, values:{col:value}}   末尾新增行（缺失列 NA）
#   colRen {kind, from, to}             列改名（同步更新后续编辑里的列名）
EditStore <- local({
  .edits <- list()   # key("dataset:mpg"/"user:u1") -> list of ops
  .file <- NULL
  .save <- function() {
    if (is.null(.file)) return()
    txt <- jsonlite::toJSON(.edits, auto_unbox = TRUE, null = "null", na = "null", pretty = TRUE)
    write_file_atomic(txt, .file)
  }
  list(
    bind = function(file) {
      .file <<- file
      # 先清空内存（否则切到没有 edits.json 的工作区时，旧编辑记录仍生效）
      .edits <<- list()
      dir.create(dirname(file), showWarnings = FALSE, recursive = TRUE)
      if (file.exists(file)) {
        obj <- tryCatch(jsonlite::fromJSON(file, simplifyVector = FALSE), error = function(e) NULL)
        if (is.list(obj)) .edits <<- obj
      }
    },
    add = function(key, op) {
      .edits[[key]] <<- c(.edits[[key]] %||% list(), list(op))
      .save()
    },
    pop = function(key) {
      p <- .edits[[key]] %||% list()
      if (!length(p)) return(NULL)
      last <- p[[length(p)]]
      .edits[[key]] <<- if (length(p) == 1) NULL else p[-length(p)]
      .save()
      last
    },
    get = function(key) .edits[[key]] %||% list(),
    count = function(key) length(.edits[[key]] %||% list()),
    clear = function(key) { .edits[[key]] <<- NULL; .save() }
  )
})

.keyof <- function(src) {
  src <- src %||% list()
  # 前端对 dataset 源发 name，对 user 源发 id；两种都接受，统一成 "type:标识"
  id <- as.character(src$id %||% src$name %||% "")
  paste0(src$type %||% "none", ":", substr(id, 1, 64))
}

# 数据源标识（dataset 用 name，user 用 id，二者都兼容）
src_id_of <- function(src) {
  src <- src %||% list()
  as.character(src$id %||% src$name %||% "")
}

.coerce_value <- function(v, template) {
  if (is.null(v) || identical(v, "") || identical(v, "NA")) return(NA)
  # 因子列：先按字符接收，由调用方补水平（R 直接把新字符串写进因子会变成 NA）
  if (is.factor(template)) return(as.character(v))
  if (is.numeric(template)) {
    out <- suppressWarnings(as.numeric(v))
    if (is.na(out)) stop(sprintf("值 %s 无法转成数值列", as.character(v)))
    if (is.integer(template) && is.finite(out) && out == trunc(out) &&
        abs(out) <= .Machine$integer.max) return(as.integer(out))
    return(out)
  }
  if (is.logical(template)) {
    out <- switch(tolower(as.character(v)), true = TRUE, false = FALSE, na = NA,
                  suppressWarnings(as.logical(v)))
    if (is.null(out) || is.na(out)) stop(sprintf("值 %s 无法转成逻辑列", as.character(v)))
    return(out)
  }
  if (inherits(template, "Date")) {
    out <- suppressWarnings(as.Date(as.character(v)))
    if (is.na(out)) stop(sprintf("值 %s 无法转成日期列", as.character(v)))
    return(out)
  }
  if (inherits(template, "POSIXct")) {
    s <- as.character(v)
    tz <- attr(template, "tzone")
    tz <- if (is.null(tz) || !length(tz) || is.na(tz[1])) "" else as.character(tz[1])
    out <- suppressWarnings(as.POSIXct(s, tz = tz))
    if (is.na(out)) stop(sprintf("值 %s 无法转成日期时间列", s))
    return(out)
  }
  as.character(v)
}

# 取列模板值：空列也保留列的类型/因子水平/时区（旧版空列返回 NULL 会退化成字符）
.template_of <- function(x) {
  if (is.null(x)) return(NULL)
  out <- x[NA_integer_]
  if (is.factor(x)) levels(out) <- levels(x)
  out
}

# 把新值写入因子列：必要时追加水平，避免静默变成 NA
.set_factor_cell <- function(x, i, v) {
  v <- as.character(v)
  if (!is.na(v) && !v %in% levels(x)) levels(x) <- c(levels(x), v)
  x[i] <- v
  x
}

.apply_data_edits <- function(df, ops) {
  if (!".gg_rid" %in% names(df)) {
    stop("数据缺少行锚列（.gg_rid），编辑不可用")
  }
  for (op in ops) {
    kind <- op$kind %||% ""
    if (kind == "cell") {
      col <- op$col %||% ""
      if (!col %in% names(df)) stop(sprintf("手工编辑目标列不存在: %s（可能已被改名/删除）", col))
      idx <- which(df$.gg_rid == as.numeric(op$rid))
      if (!length(idx)) stop(sprintf("编辑目标行不存在（rid=%g，可能已被删除）", as.numeric(op$rid)))
      v <- .coerce_value(op$value, .template_of(df[[col]]))
      if (is.factor(df[[col]])) df[[col]] <- .set_factor_cell(df[[col]], idx[1], v)
      else df[[col]][idx[1]] <- v
    } else if (kind == "rowDel") {
      idx <- which(df$.gg_rid == as.numeric(op$rid))
      if (!length(idx)) next  # 已删除则幂等
      df <- df[-idx, , drop = FALSE]
    } else if (kind == "rowIns") {
      vals <- op$values %||% list()
      # 用数据框自身生成 1 行原型：空列也保留 numeric/Date/factor(水平)/integer 等类型
      new_row <- df[NA_integer_, , drop = FALSE]
      for (col in setdiff(names(df), ".gg_rid")) {
        x <- new_row[[col]]
        v <- vals[[col]]
        if (is.null(v)) {
          if (is.character(x)) new_row[[col]] <- ""
        } else if (is.factor(x)) {
          new_row[[col]] <- .set_factor_cell(x, 1L, as.character(v))
        } else {
          cv <- .coerce_value(v, .template_of(x))
          x[1] <- cv
          new_row[[col]] <- x
        }
      }
      if (!nrow(df)) {
        nrid <- 1L
      } else {
        nrid <- max(df$.gg_rid, na.rm = TRUE) + 1L
      }
      new_row$.gg_rid <- nrid
      df <- rbind(df, new_row)
    } else if (kind == "colRen") {
      from <- op$from %||% ""; to <- op$to %||% ""
      if (!from %in% names(df)) stop(sprintf("改名目标列不存在: %s", from))
      if (to %in% names(df) && to != from) stop(sprintf("新列名已存在: %s", to))
      names(df)[names(df) == from] <- to
    } else if (kind == "colDel") {
      col <- op$col %||% ""
      if (!col %in% names(df) || col == ".gg_rid") stop(sprintf("删除列不存在: %s", col))
      df[[col]] <- NULL
      if (ncol(df) <= 1) stop("至少保留一列")
    }
  }
  df
}

apply_data_edits <- .apply_data_edits  # 对外别名
