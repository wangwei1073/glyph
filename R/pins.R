# Glyph - 图库（pins）：把单图 spec 存档供 patchwork 拼图复用
# spec 以原始 JSON 文本保存（避免 R↔JSON 反复穿梭时的形状歧义），
# 使用时以 simplifyVector=FALSE 解析回 R 列表。

Pins <- local({
  .pins <- list()
  .file <- NULL
  # 高水位：已分配过的最大编号。删掉最高编号后也不能回退复用，
  # 否则新条目会继承旧条目的缩略图/数据快照（P2-3）。
  .next <- 0L

  .pins_dir <- function() {
    if (is.null(.file)) NULL else file.path(dirname(.file), "pins")
  }
  .counter_file <- function() {
    d <- .pins_dir()
    if (is.null(d)) NULL else file.path(d, ".next_id")
  }

  .save <- function() {
    if (is.null(.file)) return()
    txt <- jsonlite::toJSON(unname(.pins), auto_unbox = TRUE, pretty = TRUE,
                            null = "null", na = "null", digits = NA)
    write_file_atomic(txt, .file)
  }
  .save_counter <- function() {
    cf <- .counter_file()
    if (is.null(cf)) return(invisible(FALSE))
    tryCatch(write_file_atomic(as.character(.next), cf),
             error = function(e) FALSE, warning = function(w) FALSE)
  }

  .load <- function() {
    if (is.null(.file) || !file.exists(.file)) return()
    obj <- tryCatch(jsonlite::fromJSON(.file, simplifyVector = FALSE),
                    error = function(e) NULL)
    if (!is.null(obj) && is.list(obj)) {
      .pins <<- obj
      # 提升回 named list（读回后是匿名列表）
      names(.pins) <<- vapply(obj, function(x) as.character(x$id %||% ""), character(1))
    }
  }

  # 旧版本删除条目时不清文件：孤儿 P*.png / P*.rds 也算用过的编号
  .scan_files_max <- function() {
    m <- 0L
    if (is.null(.file)) return(m)
    # 同时看 pins/ 子目录与工作区根目录（兼容迁移前的旧布局）
    for (d in unique(c(.pins_dir(), dirname(.file)))) {
      if (is.null(d) || is.na(d) || !nzchar(d) || !dir.exists(d)) next
      fs <- list.files(d, pattern = "^P[0-9]+\\.(png|rds)$")
      for (f in fs) {
        k <- suppressWarnings(as.integer(sub("^P([0-9]+)\\..*$", "\\1", f)))
        if (!is.na(k) && k > m) m <- k
      }
    }
    m
  }
  .max_used <- function() {
    m <- .scan_files_max()
    for (x in names(.pins)) {
      k <- suppressWarnings(as.integer(sub("^P", "", x)))
      if (!is.na(k) && k > m) m <- k
    }
    m
  }
  .next_id <- function() {
    n <- max(as.integer(.next), .max_used(), 0L, na.rm = TRUE) + 1L
    .next <<- as.integer(n)
    .save_counter()
    sprintf("P%d", n)
  }
  # 只允许删除 pins 目录内的文件；id 已在调用处限定 ^P[0-9]+$
  .unlink_artifact <- function(path) {
    d <- .pins_dir()
    if (is.null(d) || is.null(path) || !nzchar(path)) return(invisible(FALSE))
    base <- normalizePath(d, winslash = "/", mustWork = FALSE)
    target <- normalizePath(path, winslash = "/", mustWork = FALSE)
    if (!startsWith(target, paste0(base, "/"))) return(invisible(FALSE))
    unlink(target)
    invisible(TRUE)
  }

  list(
    bind = function(file) {
      .file <<- file
      # 先清空内存：切换到另一个（可能为空的）工作区时，
      # .load() 在文件不存在时会直接返回，不清空就会残留上一个工作区的条目。
      .pins <<- list()
      .next <<- 0L
      dir.create(dirname(file), showWarnings = FALSE, recursive = TRUE)
      # 缩略图/快照子目录（见 data_path / thumb_path）
      dir.create(file.path(dirname(file), "pins"), showWarnings = FALSE, recursive = TRUE)
      cf <- .counter_file()
      if (file.exists(cf)) {
        n0 <- suppressWarnings(as.integer(trimws(readLines(cf, warn = FALSE)[1])))
        if (!is.na(n0) && n0 > .next) .next <<- as.integer(n0)
      }
      .load()
      .next <<- as.integer(max(.next, .max_used()))
      .save_counter()
      invisible(TRUE)
    },
    add = function(spec_json, label = NULL, project = NULL) {
      # id 永不复用（删除后与重启后继续编号）
      id <- .next_id()
      n <- as.integer(sub("^P", "", id))
      .pins[[id]] <<- list(
        id = id,
        label = (label %||% paste0("图", n)),
        specJson = spec_json,
        project = as.character(project %||% ""),
        t = format(Sys.time(), "%m-%d %H:%M"),
        # rev：缩略图的版本号。前端把它拼进缩略图 URL（?v=rev），
        # 规格一改 rev 就变，浏览器才会重新取图 —— 否则 URL 不变，
        # 即使后端删了缓存文件、加了 no-store，浏览器也不会再发请求。
        rev = 1L
      )
      .save()
      id
    },
    remove = function(id) {
      id <- as.character(id)[1]
      # 非法 id 不得触发任何 unlink
      if (is.na(id) || !grepl("^P[0-9]+$", id)) return(invisible(FALSE))
      existed <- !is.null(.pins[[id]])
      if (existed) .pins[[id]] <<- NULL
      # 文件随条目一起删除，避免孤儿缩略图被继续提供或被新条目继承
      .unlink_artifact(file.path(.pins_dir(), paste0(id, ".png")))
      .unlink_artifact(file.path(.pins_dir(), paste0(id, ".rds")))
      if (existed) .save()
      invisible(existed)
    },
    # 覆盖更新已有条目的绘图规格（标签保持不变）
    # 返回 TRUE 表示更新成功；条目不存在返回 FALSE（调用方决定回退策略）
    # 注意：不更新 project —— 条目归属不因「编辑后保存」而改变，
    # 否则把一个无项目的共享条目改成某个项目专属后，在其他项目里就消失了。
    set_spec = function(id, spec_json) {
      if (is.null(.pins[[id]])) return(FALSE)
      .pins[[id]]$specJson <<- spec_json
      .pins[[id]]$t <<- format(Sys.time(), "%m-%d %H:%M")
      .pins[[id]]$rev <<- as.integer(.pins[[id]]$rev %||% 0L) + 1L
      .save()
      TRUE
    },
    # 只改显示名，不动 specJson / 缩略图 / project。
    # 返回 TRUE / FALSE，便于调用方区分「改了」与「条目不存在」。
    #
    # 注意必须用 <<-：`.pins[[id]]$label <- x` 在函数内会先复制一份 .pins 到本地，
    # 闭包里的原列表不会被改（R 的列表值语义）。这里此前写成 <- ，
    # 导致改名接口一直「返回成功但实际没改」。
    rename = function(id, label) {
      if (is.null(.pins[[id]])) return(FALSE)
      .pins[[id]]$label <<- label
      .save()
      TRUE
    },
    add_code = function(label, code, packages, data, renderOpts, project = NULL) {
      id <- .next_id()
      n <- as.integer(sub("^P", "", id))
      .pins[[id]] <<- list(
        id = id, type = "code",
        label = (label %||% paste0("代码图 ", n)),
        code = list(text = as.character(code),
                    packages = as.character(packages %||% character(0))),
        data = data, renderOpts = renderOpts,
        project = as.character(project %||% ""),
        t = format(Sys.time(), "%m-%d %H:%M")
      )
      .save()
      id
    },
    # 缩略图与数据快照放在 pins/ 子目录：工作区根目录只留 pins.json，
    # 整个目录可以直接纳入版本库或打包带走，不会被一堆 P*.png 铺满。
    data_path = function(id) file.path(dirname(.file), "pins", paste0(id, ".rds")),
    thumb_path = function(id) file.path(dirname(.file), "pins", paste0(id, ".png")),
    get = function(id) {
      .pins[[id]]$specJson %||% NULL
    },
    label = function(id) {
      if (is.null(.pins[[id]])) NULL else .pins[[id]]$label
    },
    list = function() {
      lapply(unname(.pins), function(it) {
        sp <- tryCatch(jsonlite::fromJSON(as.character(it$specJson %||% "{}"),
                                          simplifyVector = FALSE),
                       error = function(e) NULL)
        src <- ((sp %||% list())$data %||% list())$source %||% list()
        list(
          id = as.character(it$id),
          label = as.character(it$label %||% it$id),
          project = as.character(it$project %||% ""),
          t = as.character(it$t %||% ""),
          # 缩略图版本号：前端拼进 URL 做缓存失效（老条目没有该字段，按 0 处理）
          rev = as.integer(it$rev %||% 0L),
          src = as.character(src$name %||% ""),
          srcType = as.character(src$type %||% "none"),
          layers = length((sp %||% list())$layers %||% list()),
          type = as.character(it$type %||% "spec"),
          codePackages = as.character((it$code %||% list())$packages %||% character(0)),
          dataMode = as.character((it$data %||% list())$mode %||% "")
        )
      })
    }
  )
})

# 内部辅助：直接访问原始列表
Pins$list_full <- local({
  get_env <- environment(Pins$get)
  function() get_env$.pins
})
