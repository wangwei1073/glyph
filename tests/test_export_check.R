# 导出前检查（P0-3）：白底 / dpi / 尺寸 / 矢量 / 字体 / 字号 / 可渲染性
# 运行: Rscript tests/test_export_check.R （项目根目录）

if (.Platform$OS.type == "windows") {
  ok <- tryCatch(nzchar(Sys.setlocale("LC_CTYPE", ".UTF-8")), error = function(e) FALSE)
  if (!ok) try(Sys.setlocale("LC_CTYPE", "Chinese (Simplified)_China.utf8"), silent = TRUE)
}
options(warn = 1)
for (f in sort(list.files(file.path(getwd(), "R"), pattern = "\\.R$", full.names = TRUE))) {
  source(f, encoding = "UTF-8")
}
suppressPackageStartupMessages(library(ggplot2))

STATE <- list(version = "1.0.0", data_store = DataStore, raw_data = NULL,
              plot_dir = file.path(tempdir(), "ggcheck"),
              pin_store = Pins, edit_store = EditStore, allowed_hosts = "127.0.0.1")
META <- meta_build_lookup(ggspec_build_meta())
dir.create(STATE$plot_dir, showWarnings = FALSE, recursive = TRUE)

A <- function(...) {
  d <- list(...)
  lapply(d, function(v) list(map = as.character(v)))
}
mk_spec <- function(aes = A(x = "class", y = "hwy", fill = "class"), elements = list(),
                    layers = NULL) {
  list(
    data = list(source = list(type = "dataset", name = "mpg")),
    layers = if (is.null(layers)) list(list(geom = "boxplot", aes = aes,
                                            params = list(), stat = "")) else layers,
    scales = list(list(aes = "fill", type = "prism", params = list(palette = "floral"))),
    theme = list(base = "prism", args = list(palette = "black_and_white", base_size = 12),
                 elements = elements),
    labs = list(), guides = list(), annotations = list()
  )
}

has_issue <- function(res, id, level = NULL) {
  any(vapply(res$issues, function(i) {
    identical(i$id, id) && (is.null(level) || identical(i$level, level))
  }, logical(1)))
}

pass <- 0; fail <- 0
ok <- function(label, cond) {
  if (isTRUE(cond)) { cat("[OK]", label, "\n"); pass <<- pass + 1 }
  else { cat("[FAIL]", label, "\n"); fail <<- fail + 1 }
}

# 1) 正常导出（300dpi PNG）
r <- ggspec_export_check(mk_spec(), META, STATE, 1600, 1000, 300, "png")
ok("正常图：检查通过", isTRUE(r$ok))
ok("正常图：白底", has_issue(r, "background", "pass"))
ok("正常图：dpi 达标", has_issue(r, "dpi", "pass"))
ok("正常图：物理尺寸信息", isTRUE(r$info$widthMm > 100 && r$info$widthMm < 180))

# 2) 150dpi → warn
r <- ggspec_export_check(mk_spec(), META, STATE, 900, 560, 150, "png")
ok("低 dpi：给出 warn", has_issue(r, "dpi", "warn"))

# 3) 透明背景 → fail
r <- ggspec_export_check(
  mk_spec(elements = list(plot.background = list(type = "rect",
                                                props = list(fill = "transparent")))),
  META, STATE, 1600, 1000, 300, "png")
ok("透明背景：判定 fail", !isTRUE(r$ok) && has_issue(r, "background", "fail"))

# 4) 字号过小 → warn
r <- ggspec_export_check(
  mk_spec(elements = list(axis.text = list(type = "text", props = list(size = 3)))),
  META, STATE, 1600, 1000, 300, "png")
ok("小字号：给出 warn", has_issue(r, "textsize", "warn"))

# 5) 空画布 → fail
r <- ggspec_export_check(list(data = list(source = list(type = "none")), layers = list()),
                         META, STATE, 1600, 1000, 300, "png")
ok("空画布：判定 fail", !isTRUE(r$ok) && has_issue(r, "layers", "fail"))

# 6) 能构造但画不出来（离散值喂给数值美学的 boxplot 统计）→ fail
aes <- A(x = "class", y = "hwy", fill = "class")
aes$ymax <- list(map = "class")
r <- ggspec_export_check(mk_spec(aes = aes), META, STATE, 1600, 1000, 300, "png")
ok("渲染期错误：判定 fail", !isTRUE(r$ok) && has_issue(r, "render", "fail"))

# 7) PDF → 矢量通过
r <- ggspec_export_check(mk_spec(), META, STATE, 1600, 1000, 300, "pdf")
ok("PDF：矢量格式通过", has_issue(r, "vector", "pass"))

# 8) 期刊模板：Nature 小图给出 dpi/栏宽建议 + 可执行修复
r <- ggspec_export_check(mk_spec(), META, STATE, 900, 560, 150, "png", journal = "nature")
ok("Nature：dpi 建议带 fix", has_issue(r, "dpi", "warn") &&
     identical(r$issues[[which(vapply(r$issues, function(i) i$id == "dpi", TRUE))[1]]]$fix$action, "dpi"))
ok("Nature：栏宽建议指向 89mm",
   any(vapply(r$issues, function(i) identical(i$id, "size") && identical(i$fix$value, 89), TRUE)))

# 9) 按建议修正后应通过
r <- ggspec_export_check(mk_spec(), META, STATE, 1004, 600, 300, "png", journal = "nature")
ok("Nature：修正尺寸/分辨率后无 dpi/栏宽警告",
   !has_issue(r, "dpi", "warn") && !has_issue(r, "size", "warn"))

# 10) IEEE 8pt 下限：小字号应提示
r <- ggspec_export_check(
  mk_spec(elements = list(axis.text = list(type = "text", props = list(size = 6)))),
  META, STATE, 1040, 620, 300, "png", journal = "ieee")
ok("IEEE：6pt 低于 8pt 下限", has_issue(r, "textsize", "warn") &&
     identical(r$issues[[which(vapply(r$issues, function(i) i$id == "textsize", TRUE))[1]]]$fix$value, 8))

# 11) PLOS 不接受 PNG → 建议改 PDF
r <- ggspec_export_check(mk_spec(), META, STATE, 980, 600, 300, "png", journal = "plos")
ok("PLOS：PNG 格式警告 + 建议 PDF",
   has_issue(r, "format", "warn") &&
     identical(r$issues[[which(vapply(r$issues, function(i) i$id == "format", TRUE))[1]]]$fix$value, "pdf"))

# 12) P2-5 代码图检查：求值期 print(p) 不得留下 Rplots.pdf / 泄漏图形设备
# 先关掉 setup 阶段 ggspec_build_meta() 可能打开的默认设备，保证本节从「无设备」开始
if (as.integer(grDevices::dev.cur()) != 1L) try(grDevices::dev.off(), silent = TRUE)
old_wd <- getwd()
tmp_wd <- tempfile("ggcheck-wd-")
dir.create(tmp_wd)
tryCatch({
  setwd(tmp_wd)
  dev_before <- grDevices::dev.cur()
  code_plot <- paste("p <- ggplot2::ggplot(mpg, ggplot2::aes(class, hwy)) + ggplot2::geom_boxplot()",
                     "print(p)", sep = "\n")
  r <- ggspec_export_check(list(data = list(source = list(type = "none")), layers = list()),
                           META, STATE, 1600, 1000, 300, "png", code = code_plot)
  ok("代码图检查：含 print(p) 仍通过", isTRUE(r$ok))
  ok("代码图检查：不在工作目录留下 Rplots.pdf",
     !file.exists(file.path(tmp_wd, "Rplots.pdf")))
  ok("代码图检查：图形设备未泄漏", identical(grDevices::dev.cur(), dev_before))
  code_bad <- paste(code_plot, "stop('boom')", sep = "\n")
  r2 <- ggspec_export_check(list(data = list(source = list(type = "none")), layers = list()),
                            META, STATE, 1600, 1000, 300, "png", code = code_bad)
  ok("代码图检查：代码报错返回 fail 而非抛错", identical(r2$ok, FALSE))
  ok("代码图检查：报错路径也不留下 Rplots.pdf",
     !file.exists(file.path(tmp_wd, "Rplots.pdf")))
  ok("代码图检查：报错路径也不泄漏设备", identical(grDevices::dev.cur(), dev_before))
}, finally = {
  setwd(old_wd)
  unlink(tmp_wd, recursive = TRUE)
})

cat(sprintf("\n===== 导出检查测试: %d 通过 / %d 失败 =====\n", pass, fail))
quit(status = if (fail > 0) 1 else 0)
