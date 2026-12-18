# 用真实绘图管线验证契约适配层（不是构造数据）
#
# 与 tests/test_contract.R 的区别：那个只验结构；这个真跑
#   spec → spec_to_code（生成 R 代码）→ ggspec_render_file（真出 PNG）
# 再用真实产出调用 gg_contract_result。
#
# 运行：Rscript tests/test_contract_real.R（由 run_tests.R 自动发现）

# ---- 锚定仓库根（允许从任意工作目录直接运行）----
argsfile <- grep("^--file=", commandArgs(FALSE), value = TRUE)
if (length(argsfile)) {
  sd <- dirname(normalizePath(sub("^--file=", "", argsfile[1]), winslash = "/",
                             mustWork = FALSE))
  root <- if (identical(basename(sd), "tests")) dirname(sd) else sd
  if (file.exists(file.path(root, "R", "contract.R"))) setwd(root)
}

# ---- 载入源码（Glyph 不是包，直接 source）----
for (f in list.files("R", pattern = "\\.R$", full.names = TRUE)) {
  source(f, local = FALSE, encoding = "UTF-8")
}
library(jsonlite)
# 渲染代码在 new.env(parent = globalenv()) 里求值，依赖已 attach 的包；
# 服务器启动时会 library(ggplot2)，这里等价补上，否则 ggplot() 找不到。
library(ggplot2)

fail <- 0L; pass <- 0L
chk <- function(name, cond, detail = NULL) {
  if (isTRUE(cond)) { pass <<- pass + 1L; cat("  ok   ", name, "\n", sep = "") }
  else { fail <<- fail + 1L
         cat("  FAIL ", name, if (!is.null(detail)) paste0(" — ", detail) else "", "\n", sep = "") }
}

out_dir <- file.path(tempdir(), "glyph-contract")
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

# ---- 真实 spec：内置数据集 mtcars，散点 + 平滑线 ----
spec <- list(
  data = list(source = list(type = "dataset", name = "mtcars")),
  layers = list(
    list(geom = "point", aes = list(x = list(map = "wt"), y = list(map = "mpg"),
                                     color = list(map = "cyl"))),
    list(geom = "smooth", aes = list(x = list(map = "wt"), y = list(map = "mpg")))
  )
)
state <- list(meta = list(), edit_store = NULL, data_store = NULL)

cat("=== 真实绘图管线 ===\n")
gen <- tryCatch(spec_to_code(spec, state$meta, state),
                error = function(e) { cat("  代码生成失败:", conditionMessage(e), "\n"); NULL })
if (is.null(gen)) quit(status = 1L)

chk("生成了 R 代码", nzchar(gen$code %||% ""))
chk("代码含 ggplot(", grepl("ggplot\\(", gen$code))
chk("代码含 geom_point", grepl("geom_point", gen$code))
chk("代码含 geom_smooth", grepl("geom_smooth", gen$code))
cat("  代码首行:", strsplit(gen$code, "\n")[[1]][1], "\n")

data_df <- ggspec_resolve_data(spec, state)
chk("解析到数据集", is.data.frame(data_df), class(data_df)[1])
cat("  数据:", nrow(data_df), "行 ×", ncol(data_df), "列\n")

rf <- tryCatch(
  ggspec_render_file(gen$eval_code, list(df = data_df),
                     width = 800, height = 500, dpi = 1, format = "png"),
  error = function(e) { cat("  渲染失败:", conditionMessage(e), "\n"); NULL }
)
if (is.null(rf)) quit(status = 1L)

chk("渲染出 PNG 文件", file.exists(rf$path), rf$path)
chk("文件非空", file.exists(rf$path) && file.info(rf$path)$size > 1000,
    paste0(file.info(rf$path)$size, " 字节"))

# ---- 适配层转换（用真实产出）----
r <- gg_contract_result(
  title = "mtcars：车重与油耗（按气缸数着色）",
  files = basename(rf$path),
  code = gen$code,
  spec = spec,
  snap = NULL,
  geoms = c("point", "smooth")
)

probs <- gg_contract_validate(r)
fatal <- probs[grepl("^FATAL:", probs)]

cat("\n=== 契约转换 ===\n")
chk("无 FATAL", length(fatal) == 0L, paste(fatal, collapse = "；"))
chk("validate 全通过", length(probs) == 0L, paste(probs, collapse = "；"))
chk("tool 为 glyph", identical(r$tool, "glyph"))
chk("method 为 plot_point", identical(r$method, "plot_point"))
chk("figures 有 1 张", length(r$figures) == 1L)
chk("figures 指向真实文件", basename(r$figures[[1]]) == basename(rf$path))
chk("extras.code 存了真实代码", grepl("ggplot\\(", r$extras$code))
chk("extras.spec 存了规格", is.list(r$extras$spec))
chk("图形要素表存在", length(r$tables) == 1L)
chk("要素表含 X/Y 轴",
    all(c("X 轴", "Y 轴") %in% vapply(r$tables[[1]]$rows, function(x) x[[1]], "")))
chk("要素表读取到全部可见图层（geoms/X/Y 均合并）", {
  rv <- function(key) {
    rr <- Filter(function(row) identical(row[[1]], key), r$tables[[1]]$rows)
    if (length(rr)) rr[[1]][[2]] else ""
  }
  grepl("point", rv("图形类型")) && grepl("smooth", rv("图形类型")) &&
    grepl("wt", rv("X 轴")) && grepl("mpg", rv("Y 轴"))
})
chk("单元格全是字符串",
    all(vapply(r$tables[[1]]$rows,
               function(row) all(vapply(row, is.character, logical(1))), logical(1))))

# JSON 互通
js <- toJSON(r, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
chk("figures 序列化为数组", grepl('"figures":\\[', js))
chk("notes 序列化为数组", grepl('"notes":\\[', js))
chk("tables 序列化为数组", grepl('"tables":\\[', js))
chk("extras.geoms 序列化为数组（多元素）", grepl('"geoms":\\["point","smooth"\\]', js))
chk("JSON 重新解析后校验仍通过",
    identical(gg_contract_validate(fromJSON(js, simplifyVector = FALSE)), character(0)))
chk("code 中的换行未破坏 JSON", nchar(js) > 200)

# ---- 反向用例：没有图必须拒绝 ----
err <- tryCatch({ gg_contract_result("空图", character(0)); NULL }, error = function(e) e)
chk("没有图时报错", !is.null(err))

# ---- 多图层：图形要素应能反映 ----
r2 <- gg_contract_result("多图层", basename(rf$path), code = gen$code,
                         spec = spec, geoms = c("point", "smooth"))
chk("多图层 method 取首个 geom", identical(r2$method, "plot_point"))
chk("多图层 notes 提到要素个数", any(grepl("2 个图形要素", r2$notes)))

cat("\n契约摘要:\n")
cat("  title  ", r$title, "\n")
cat("  method ", r$method, "\n")
cat("  figures", paste(unlist(r$figures), collapse = ", "), "\n")
cat("  tables ", paste(vapply(r$tables, function(t) t$caption, ""), collapse = " | "), "\n")

cat(sprintf("\n%s\n", if (fail == 0L) "全部通过" else paste("失败", fail, "项")))
if (fail > 0L) quit(status = 1L)
