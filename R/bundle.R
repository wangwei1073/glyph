# Glyph - 可复现包（P1-3）
# 一次导出：图（PNG+PDF）+ 原始数据 CSV + 可运行代码 + sessionInfo + 图注草稿 + 项目文件
# 全部打成一个 zip，解压后 `Rscript figure.R` 即可复现。

# "pkg 版本" 串；包未安装时返回 absent（按 %s 填入包名的模板，缺省空串）
.pkg_ver <- function(p, absent = "") {
  if (!requireNamespace(p, quietly = TRUE)) {
    return(if (nzchar(absent)) sprintf(absent, p) else "")
  }
  sprintf("%s %s", p, as.character(utils::packageVersion(p)))
}

# 单文件完整脚本使用的类型化快照内联；过大或列类型无法安全内联时明确报错
.standalone_device_lines <- function(width = 1600, height = 1000, dpi = 150) {
  width <- as.integer(max(16, width %||% 1600))
  height <- as.integer(max(16, height %||% 1000))
  dpi <- as.integer(max(24, dpi %||% 150))
  c(
    "# 非交互运行（Rscript --vanilla）时选用支持系统字体的设备，避免默认 pdf 无法解析中文字体族",
    "if (!interactive()) {",
    "  options(device = function(...) {",
    "    if (requireNamespace(\"ragg\", quietly = TRUE)) {",
    sprintf("      ragg::agg_png(\"Rplots.png\", width = %d, height = %d, units = \"px\", res = %d)", width, height, dpi),
    "    } else if (capabilities(\"cairo\")) {",
    "      grDevices::cairo_pdf(\"Rplots.pdf\")",
    "    } else if (.Platform$OS.type == \"windows\") {",
    sprintf("      grDevices::png(\"Rplots.png\", width = %d, height = %d, units = \"px\", res = %d)", width, height, dpi),
    "    } else {",
    "      grDevices::pdf(\"Rplots.pdf\")",
    "    }",
    "  })",
    "}"
  )
}

.bundle_row_names_code <- function(df) {
  n <- nrow(df)
  if (n == 0L) return("integer(0)")
  rn <- rownames(df)
  if (identical(rn, as.character(seq_len(n)))) return(sprintf("c(NA_integer_, -%dL)", n))
  paste0("c(", paste(vapply(rn, r_string, character(1)), collapse = ", "), ")")
}

.bundle_snapshot_inline_lines <- function(df, df_name = "df",
                                          max_rows = 5000L, max_cols = 100L) {
  if (!is.data.frame(df)) stop("数据快照格式无效：需要 data.frame", call. = FALSE)
  if (nrow(df) > max_rows || ncol(df) > max_cols) {
    stop(sprintf("数据快照过大（%d 行 × %d 列），单文件完整脚本无法内联；请改用可复现包（bundle）导出",
                 nrow(df), ncol(df)), call. = FALSE)
  }
  cols <- names(df)
  supported <- vapply(df, function(x) is.factor(x) || is.numeric(x) || is.character(x) ||
                        is.logical(x) || inherits(x, "Date") || inherits(x, "POSIXct"), logical(1))
  if (length(cols) && !all(supported)) {
    stop(sprintf("数据快照含无法内联的列类型：%s", paste(cols[!supported], collapse = "、")),
         call. = FALSE)
  }
  row_names <- .bundle_row_names_code(df)
  if (!length(cols)) {
    return(paste0(df_name, " <- structure(list(), names = character(0), class = \"data.frame\", row.names = ",
                  row_names, ")"))
  }
  vals <- vapply(cols, function(nm) .inline_col_code(df[[nm]]), character(1))
  c(sprintf("%s <- structure(list(", df_name),
    paste0("  ", vals, collapse = ",\n"),
    sprintf("), names = c(%s), class = \"data.frame\", row.names = %s)",
            paste(vapply(cols, r_string, character(1)), collapse = ", "), row_names))
}

ggspec_bundle <- function(spec, meta, state, width = 1600, height = 1000,
                          dpi = 300, format = "png", journal = NULL, project_id = NULL,
                          code = NULL, snapshot_df = NULL) {
  spec <- spec %||% list()
  is_code <- is.character(code) && length(code) == 1L && nzchar(code)
  # 已打开的图库代码图可能正使用保存时的数据快照；此时 figure.R 的数据来源
  # 必须是该快照本身，不能把当前 spec 指向的原始数据/数据集当作用户数据。
  use_snapshot <- is_code && !is.null(snapshot_df)
  if (use_snapshot && !is.data.frame(snapshot_df)) {
    stop("数据快照格式无效：需要 data.frame")
  }
  if (isTRUE((spec$combine %||% list())$active)) {
    stop("拼图模式暂不支持可复现包：请先关闭「渲染组合图」")
  }
  # 代码图没有图层，但确实有内容可打包 —— 之前会误报「画布为空」
  has_layers <- is_code || length(spec$layers %||% list()) > 0
  if (!has_layers) stop("画布为空，没有可打包的内容")

  bdir <- file.path(tempdir(), paste0("ggbundle-", as.integer(stats::runif(1, 1, 1e9))))
  dir.create(bdir, showWarnings = FALSE, recursive = TRUE)
  on.exit(unlink(bdir, recursive = TRUE), add = TRUE)

  src <- (spec$data %||% list())$source %||% list(type = "none")
  is_user <- !use_snapshot && identical(src$type, "user")
  data_file <- if (use_snapshot || is_user) "data.rds" else NULL

  # ---- 数据 ----
  # 可复现包以类型化 RDS 作为 figure.R 的真实数据源（完整保留因子/日期/时区/NA/精度）；
  # data.csv 仍随包提供，供人工查看与旧项目/测试兼容，但不再参与 figure.R 还原。
  data_label <- ""
  if (use_snapshot) {
    snap <- snapshot_df
    saveRDS(snap, file.path(bdir, "data.rds"))
    vis <- snap[, setdiff(names(snap), ".gg_rid"), drop = FALSE]
    tryCatch(utils::write.csv(vis, file.path(bdir, "data.csv"), row.names = FALSE, na = "",
                              fileEncoding = "UTF-8"), error = function(e) NULL)
    data_label <- sprintf("代码图保存的数据快照（%d 行 × %d 列）", nrow(vis), ncol(vis))
  } else if (is_user) {
    d <- state$data_store$get(src_id_of(src))
    if (is.null(d)) stop("上传数据不存在或已失效，无法打包")
    d <- d[, setdiff(names(d), ".gg_rid"), drop = FALSE]
    utils::write.csv(d, file.path(bdir, "data.csv"), row.names = FALSE, na = "",
                     fileEncoding = "UTF-8")
    saveRDS(d, file.path(bdir, "data.rds"))
    info <- state$data_store$info(src_id_of(src)) %||% list()
    data_label <- sprintf("%s（%d 行 × %d 列）", info$label %||% "上传数据", nrow(d), ncol(d))
  } else if (identical(src$type, "dataset")) {
    d <- tryCatch(dataset_load(src$name), error = function(e) NULL)
    data_label <- sprintf("%s（内置数据集%s）", src$name,
                          if (is.null(d)) "" else sprintf("，%d 行 × %d 列", nrow(d), ncol(d)))
  }

  # ---- 代码 ----
  prep_errors <- character(0)
  if (use_snapshot) {
    # 快照已是「数据准备 + 手工编辑」后的数据，直接作为 df 注入；不能再次套用 prep
    preamble <- sprintf("%s <- readRDS(%s)", "df", r_string(data_file))
    writeLines(c("library(ggplot2)",
                 .standalone_device_lines(width, height, dpi),
                 sprintf("# 数据来源：代码图保存的数据快照（%d 行 × %d 列）", nrow(snapshot_df), ncol(snapshot_df)),
                 preamble, "", code), file.path(bdir, "figure.R"), useBytes = TRUE)
  } else if (is_code) {
    # 代码图：figure.R = 数据准备行 + 用户自己的代码，保证解压后能直接 Rscript 复现
    preamble <- .data_lines(spec, state, df_name = "df", data_file = data_file)
    prep_errors <- attr(preamble, "prepErrors") %||% character(0)
    if (length(prep_errors)) stop("数据准备出错：", paste(prep_errors, collapse = "；"))
    writeLines(c("library(ggplot2)", .standalone_device_lines(width, height, dpi),
                 preamble, "", code), file.path(bdir, "figure.R"), useBytes = TRUE)
  } else {
    gen <- spec_to_code(spec, meta, state, data_file = data_file)
    prep_errors <- gen$prepErrors %||% character(0)
    if (length(prep_errors)) stop("数据准备出错：", paste(prep_errors, collapse = "；"))
    code_lines <- strsplit(gen$code, "\n", fixed = TRUE)[[1]]
    if (!length(code_lines) || !identical(trimws(code_lines[1]), "library(ggplot2)")) {
      code_lines <- c("library(ggplot2)", code_lines)
    } else {
      code_lines <- code_lines[-1]
    }
    writeLines(c("library(ggplot2)", .standalone_device_lines(width, height, dpi), code_lines),
               file.path(bdir, "figure.R"), useBytes = TRUE)
  }

  # ---- 图（PNG + PDF） ----
  fig_files <- character(0)
  for (fmt in c("png", "pdf")) {
    rf <- tryCatch({
      if (is_code) {
        if (use_snapshot) {
          ggspec_export_code(code, spec, state, width, height, dpi, fmt, data_df = snapshot_df)
        } else {
          ggspec_export_code(code, spec, state, width, height, dpi, fmt)
        }
      }
      else ggspec_export(spec, meta, state, width, height, dpi, fmt)
    }, error = function(e) e)
    if (inherits(rf, "error")) stop("图形导出失败：", conditionMessage(rf))
    dst <- file.path(bdir, paste0("figure.", fmt))
    file.copy(rf$path, dst, overwrite = TRUE)
    unlink(rf$path)
    fig_files <- c(fig_files, dst)
  }

  # ---- 运行环境 ----
  writeLines(capture.output(sessionInfo()), file.path(bdir, "sessionInfo.txt"))

  # ---- 图注草稿 ----
  tpl <- journal_get(journal)
  w_mm <- round(width / max(dpi, 1) * 25.4, 1)
  h_mm <- round(height / max(dpi, 1) * 25.4, 1)
  # 依赖包清单：spec 路径用生成器给的；代码图路径从代码里的 library() 解析
  if (is_code) {
    hits <- regmatches(code, gregexpr("library\\(\\s*[\"']?([A-Za-z0-9._]+)", code, perl = TRUE))[[1]]
    code_pkgs <- sub("library\\(\\s*[\"']?", "", hits)
    pkgs <- unique(c("ggplot2", code_pkgs))
  } else {
    pkgs <- unique(c("ggplot2", sub("^library\\((.*)\\)$", "\\1", gen$packages %||% character(0))))
  }
  ver_line <- paste(Filter(nzchar, vapply(pkgs, .pkg_ver, "")), collapse = " · ")
  # 数据文件校验哈希：审稿返修时核对数据版本用
  data_hash <- if (use_snapshot || is_user)
    tryCatch(as.character(tools::md5sum(file.path(bdir, "data.rds"))), error = function(e) NULL)
    else NULL
  caption <- c(
    sprintf("# %s", (spec$labs %||% list())$title %||% "Glyph figure"),
    "",
    sprintf("- 数据来源：%s", if (nzchar(data_label)) data_label else "未使用数据"),
    if (!is.null(data_hash)) sprintf("- 数据校验 (MD5): %s", data_hash),
    sprintf("- 图形尺寸：%s × %s mm @ %d dpi（PNG）/ 同尺寸 PDF", w_mm, h_mm, dpi),
    if (!is.null(tpl)) sprintf("- 目标期刊模板：%s", tpl$label),
    sprintf("- 生成时间：%s", format(Sys.time(), "%Y-%m-%d %H:%M")),
    sprintf("- 软件环境：%s", ver_line),
    "",
    "> 图注为自动生成的草稿：数据来源、统计方法与缩写请在投稿前人工核对。"
  )
  writeLines(caption, file.path(bdir, "caption.md"), useBytes = TRUE)

  # ---- 项目文件（可重新导入 Glyph） ----
  env_data <- NULL
  if (is_user) {
    env_data <- list(
      sourceKey = .keyof(src),
      label = (state$data_store$info(src_id_of(src)) %||% list())$label %||% "上传数据",
      csv = paste(readLines(file.path(bdir, "data.csv"), warn = FALSE), collapse = "\n"),
      edits = (state$edit_store %||% list(get = function(k) list()))$get(.keyof(src))
    )
  }
  project <- list(app = "ggplotgui", format = 2, savedAt = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ"),
                  projectId = as.character(project_id %||% ""),
                  spec = spec, data = env_data)
  writeLines(jsonlite::toJSON(project, auto_unbox = TRUE, null = "null", digits = NA, pretty = TRUE),
             file.path(bdir, "project.json"), useBytes = TRUE)

  # ---- 说明 ----
  readme <- c(
    "Glyph 可复现包",
    "=============",
    "",
    "文件：",
    sprintf("- figure.png / figure.pdf   最终图（%s × %s mm @ %d dpi）", w_mm, h_mm, dpi),
    "- figure.R                 生成该图的 R 代码（工作目录 = 本文件夹）",
    if (use_snapshot)
      "- data.rds                 代码图保存的数据快照（RDS，保留类型/NA/精度；figure.R 直接读取）"
    else if (is_user)
      c("- data.rds                 本次使用的原始数据（RDS，保留因子/日期/时区/NA/精度；加工步骤写在代码里）",
        "- data.csv                 同源原始数据的 CSV 可读副本（仅供查看，figure.R 读取 data.rds）"),
    "- sessionInfo.txt          运行环境与包版本",
    "- caption.md               图注草稿（需人工核对）",
    "- project.json             可重新导入 Glyph 的项目文件",
    "",
    "复现：",
    "1. 安装代码中用到的包（见 sessionInfo.txt）",
    "2. 在本文件夹执行：Rscript figure.R",
    "",
    "说明：",
    if (use_snapshot) "- data.csv（如有）仅是可读副本；figure.R 以 data.rds 为准，勿手工改动 data.rds。"
    else "- 内置数据集（如 mpg）由 ggplot2 提供，无需 data.rds / data.csv。",
    "- 手工编辑（单元格/增删行）已写入 figure.R，数据文件保持原始状态。"
  )
  writeLines(readme, file.path(bdir, "README.txt"), useBytes = TRUE)

  # ---- 打包 ----
  fname <- sprintf("ggplotgui-bundle-%s.zip", format(Sys.time(), "%Y%m%d-%H%M%S"))
  zip_path <- file.path(bdir, fname)
  files <- list.files(bdir, full.names = FALSE)
  files <- setdiff(files, fname)
  if (requireNamespace("zip", quietly = TRUE)) {
    zip::zipr(zip_path, files = files, root = bdir)
  } else {
    old <- setwd(bdir); on.exit(setwd(old), add = TRUE)
    utils::zip(zipfile = zip_path, files = files)
  }
  if (!file.exists(zip_path)) stop("打包失败")
  dst <- file.path(state$plot_dir, fname)
  dir.create(state$plot_dir, showWarnings = FALSE, recursive = TRUE)
  if (!file.copy(zip_path, dst, overwrite = TRUE)) stop("可复现包写入失败")
  list(path = dst, filename = fname, files = files,
       widthMm = w_mm, heightMm = h_mm, dpi = dpi)
}

# 一键完整脚本：与可复现包 figure.R 同源（数据准备 + 绘图代码），
# 外加头部环境注释（生成时间 / R 版本 / 依赖包与版本 / 安装命令）。
# 数据用内联或 TODO 占位（不走 data.csv），粘贴到 RStudio 即可复跑。
ggspec_full_script <- function(spec, meta, state, code = NULL, snapshot_df = NULL) {
  spec <- spec %||% list()
  is_code <- is.character(code) && length(code) == 1L && nzchar(code)
  use_snapshot <- is_code && !is.null(snapshot_df)
  if (use_snapshot && !is.data.frame(snapshot_df)) {
    stop("数据快照格式无效：需要 data.frame")
  }
  has_layers <- is_code || length(spec$layers %||% list()) > 0
  if (!has_layers) stop("画布为空，没有可导出的内容")

  pkgs <- character(0)
  if (use_snapshot) {
    # 代码图快照：单文件内联类型化快照作为 df，不读取当前 spec 数据源/不重跑 prep
    body_lines <- c(.bundle_snapshot_inline_lines(snapshot_df, "df"), "", code)
    hits <- regmatches(code, gregexpr("library\\(\\s*[\"']?([A-Za-z0-9._]+)", code, perl = TRUE))[[1]]
    pkgs <- unique(c("ggplot2", sub("library\\(\\s*[\"']?", "", hits)))
  } else if (is_code) {
    preamble <- .data_lines(spec, state, df_name = "df", data_file = NULL)
    prep_errors <- attr(preamble, "prepErrors") %||% character(0)
    if (length(prep_errors)) stop("数据准备出错：", paste(prep_errors, collapse = "；"))
    body_lines <- c(preamble, "", code)
    hits <- regmatches(code, gregexpr("library\\(\\s*[\"']?([A-Za-z0-9._]+)", code, perl = TRUE))[[1]]
    pkgs <- unique(c("ggplot2", sub("library\\(\\s*[\"']?", "", hits)))
  } else {
    gen <- spec_to_code(spec, meta, state)
    prep_errors <- gen$prepErrors %||% character(0)
    if (length(prep_errors)) stop("数据准备出错：", paste(prep_errors, collapse = "；"))
    body_lines <- strsplit(gen$code, "\n", fixed = TRUE)[[1]]
    pkgs <- unique(c("ggplot2", sub("^library\\((.*)\\)$", "\\1", gen$packages %||% character(0))))
  }
  # 顶部统一输出 library(ggplot2)；若生成代码首行已有则由顶部独占，避免重复
  if (length(body_lines) && identical(trimws(body_lines[1]), "library(ggplot2)")) {
    body_lines <- body_lines[-1]
  }
  header <- c(
    "# 由 Glyph 生成的完整复现脚本",
    sprintf("# 生成时间：%s | %s", format(Sys.time(), "%Y-%m-%d %H:%M"), R.version.string),
    sprintf("# 依赖包：%s", paste(vapply(pkgs, .pkg_ver, "", absent = "%s (未安装)"), collapse = ", ")),
    sprintf("# 缺包时先运行：install.packages(c(%s))",
            paste(sprintf('"%s"', pkgs), collapse = ", ")),
    "",
    "# ============ 数据准备 ============"
  )
  c("library(ggplot2)", .standalone_device_lines(), header, body_lines)
}
