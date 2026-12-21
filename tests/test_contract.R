# 结果契约（ResultSchema v1）适配层测试（单元/结构）
#
# 运行：Rscript tests/test_contract.R（由 run_tests.R 自动发现，文件名须为 test_*.R）

# ---- 锚定仓库根（允许从任意工作目录直接运行）----
argsfile <- grep("^--file=", commandArgs(FALSE), value = TRUE)
if (length(argsfile)) {
  sd <- dirname(normalizePath(sub("^--file=", "", argsfile[1]), winslash = "/",
                             mustWork = FALSE))
  root <- if (identical(basename(sd), "tests")) dirname(sd) else sd
  if (file.exists(file.path(root, "R", "contract.R"))) setwd(root)
}

# ---- 载入依赖（与运行时一致的最小集合）----
`%||%` <- function(a, b) if (is.null(a)) b else a
source("R/contract.R")

fail <- 0L
pass <- 0L
chk <- function(name, cond) {
  if (isTRUE(cond)) {
    pass <<- pass + 1L
    cat(sprintf("  ok   %s\n", name))
  } else {
    fail <<- fail + 1L
    cat(sprintf("  FAIL %s\n", name))
  }
}

cat("契约适配层自测（Glyph）\n")

SPEC <- list(geom = "point", x = "年龄", y = "收缩压",
             color = "组别", dataset = "RCT 基线数据")

# 1. 基本转换
r <- gg_contract_result(
  title = "年龄 vs 收缩压（按组别着色）",
  files = c("plot_1.png"),
  code = 'ggplot(df, aes(年龄, 收缩压, color = 组别)) + geom_point()',
  spec = SPEC, snap = "snap-17f4bada", geoms = c("point")
)
chk("合契约（无 FATAL）", sum(grepl("^FATAL:", gg_contract_validate(r))) == 0L)
chk("合法结果无任何校验问题", identical(gg_contract_validate(r), character(0)))
chk("conforming 返回标量 logical TRUE", identical(gg_contract_conforming(r), TRUE))
chk("顶层字段齐全", identical(r$schema, "medsuite.result/1") &&
      identical(r$tool, "glyph") &&
      identical(r$method, "plot_point") &&
      nzchar(r$title))
chk("figures 非空", length(r$figures) == 1L)
chk("snap 原样透传、snap_hash 为 NULL", identical(r$snap, "snap-17f4bada") &&
      is.null(r$snap_hash))

# 关键：数组字段必须序列化成 JSON 数组。
# jsonlite 的 auto_unbox=TRUE 会把长度为 1 的原子向量降成标量，
# 所以 R 侧一律用 list()。单图、单 geom、单条 notes、单列表格都要检查。
js <- jsonlite::toJSON(r, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
chk("figures 序列化成 JSON 数组", grepl('"figures":\\["', js))
chk("单元素 geoms 序列化成 JSON 数组", grepl('"geoms":\\["point"\\]', js))
chk("单条 notes 也序列化成数组", {
  r1 <- gg_contract_result("图", "a.png", notes = "只有一条说明")
  js1 <- jsonlite::toJSON(r1, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  grepl('"notes":\\["', js1)
})
chk("tables / rows / columns 序列化为数组",
    grepl('"tables":\\[\\{', js) && grepl('"columns":\\["', js) &&
      grepl('"rows":\\[\\["', js))
chk("extras 序列化为对象而非数组", grepl('"extras":\\{', js))
chk("嵌套在 extras 里的 spec/geoms 不被降级", {
  rj <- jsonlite::toJSON(r, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  p <- jsonlite::fromJSON(rj, simplifyVector = FALSE)
  identical(length(p$extras$geoms), 1L) && is.list(p$extras$geoms) &&
    identical(p$extras$geoms[[1]], "point")
})
chk("生成的 JSON 重新解析后仍零问题", {
  p <- jsonlite::fromJSON(js, simplifyVector = FALSE)
  identical(gg_contract_validate(p), character(0))
})
chk("代码写进 extras.code", grepl("geom_point", r$extras$code))
chk("图形要素表存在且列数为 2", length(r$tables) == 1L &&
      length(r$tables[[1]]$columns) == 2L)
chk("表内每行是数组、单元格全是字符串",
    all(vapply(r$tables[[1]]$rows, function(x) {
      is.list(x) && length(x) == 2L &&
        all(vapply(x, function(cell) is.character(cell) && length(cell) == 1L, logical(1)))
    }, logical(1))))

# 2. 无 spec 时不崩，且没有表（契约允许空数组）
r2 <- gg_contract_result("仅图", "a.png", geoms = c("bar"))
chk("无 spec 时 tables 为空数组", identical(r2$tables, list()))
chk("无 spec 时 JSON tables 为 []", {
  js2 <- jsonlite::toJSON(r2, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  grepl('"tables":\\[\\]', js2)
})
chk("无 spec 结果仍合契约", identical(gg_contract_conforming(r2), TRUE))
chk("空 geoms 也是 JSON 数组", {
  r0 <- gg_contract_result("图", "a.png")
  js0 <- jsonlite::toJSON(r0, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  grepl('"geoms":\\[\\]', js0) && identical(r0$extras$geoms, list()) &&
    identical(gg_contract_conforming(r0), TRUE)
})

# 3. 多图（一次出多张）
r3 <- gg_contract_result("组合图", c("a.png", "b.png", "c.png"), geoms = c("line"))
chk("多图全部保留", length(r3$figures) == 3L)
chk("多 geoms 也序列化为数组", {
  j3 <- jsonlite::toJSON(gg_contract_result("图", "a.png", geoms = c("point", "line")),
                         auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  grepl('"geoms":\\["point","line"\\]', j3)
})

# 4. 无图必须拒绝；NA/空路径被过滤
err <- tryCatch({ gg_contract_result("空", character(0)); NULL }, error = function(e) e)
chk("没有图时报错", !is.null(err))
err2 <- tryCatch({ gg_contract_result("只有 NA", c(NA_character_, "")); NULL }, error = function(e) e)
chk("只有 NA/空路径也报错", !is.null(err2))
rf <- gg_contract_result("过滤坏路径", c("a.png", NA_character_, "", "b.png"))
chk("NA/空文件路径被过滤", identical(unlist(rf$figures), c("a.png", "b.png")))
chk("过滤后的 figures 是数组且合契约",
    grepl('"figures":\\["a.png","b.png"\\]',
          jsonlite::toJSON(rf, auto_unbox = TRUE, null = "null", na = "null", digits = NA)) &&
      identical(gg_contract_conforming(rf), TRUE))

# 5. 默认标题 / NA 标题、代码、notes 归一化
chk("空标题时给出默认名", identical(gg_contract_result("", "a.png")$title, "自定义图形"))
chk("NA 标题回落默认名", identical(gg_contract_result(NA_character_, "a.png")$title, "自定义图形"))
chk("零长度标题回落默认名", identical(gg_contract_result(character(0), "a.png")$title, "自定义图形"))
rn <- gg_contract_result(NA_character_, "a.png", code = NA_character_,
                         notes = c(NA_character_, "", "说明", NA))
chk("NA 代码归一化为空串", identical(rn$extras$code, ""))
chk("notes 过滤 NA/空值", all(c("说明") %in% unlist(rn$notes)) &&
      !any(is.na(unlist(rn$notes))) && !any(!nzchar(unlist(rn$notes))))
chk("归一化后 title/code 不产生 JSON null", {
  jn <- jsonlite::toJSON(rn, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  !grepl('"title":null', jn, fixed = TRUE) && !grepl('"code":null', jn, fixed = TRUE)
})
chk("归一化后的结果合契约", identical(gg_contract_conforming(rn), TRUE))

# 6. 校验器规则（合法数组形状）
base_ok <- function() list(method = "plot", title = "t", tool = "glyph",
                           tables = list(), figures = list("x.png"))
with_field <- function(field, value, base = base_ok()) {
  base[field] <- list(value)
  base
}
chk("校验器发现行数不匹配",
    any(grepl("^FATAL:.*列", gg_contract_validate(list(
      method = "plot", title = "t", tool = "glyph",
      tables = list(list(columns = list("a", "b"), rows = list(list("1")))),
      figures = list("x.png"))))))
chk("校验器发现缺图", any(grepl("必须含至少一张图",
    gg_contract_validate(list(method = "plot", title = "t", tables = list())))))
chk("数字单元格只告警（strict=FALSE 仍 conforming）", {
  x <- list(method = "m", title = "t", tool = "glyph",
            tables = list(list(columns = list("a"), rows = list(list(1.5)))),
            figures = list("x.png"))
  p <- gg_contract_validate(x)
  any(grepl("^WARN:", p)) && !any(grepl("^FATAL:", p)) &&
    identical(gg_contract_conforming(x), TRUE)
})

# 7. 严格标量：NA / 零长度 / 错误类型不能绕过；校验器绝不抛错
base_res <- function() list(schema = "medsuite.result/1", tool = "glyph",
                            method = "m", title = "t", ts = "2026-12-18 12:00:00",
                            snap = NULL, snap_hash = NULL, n = NULL,
                            tables = list(), figures = list("x.png"))
setf <- function(field, value) {
  x <- base_res()
  x[field] <- list(value)
  x
}
bad_cases <- list(
  method_NA = setf("method", NA_character_),
  method_zero = setf("method", character(0)),
  method_num = setf("method", 1),
  method_vec = setf("method", c("a", "b")),
  method_empty = setf("method", "  "),
  title_NA = setf("title", NA_character_),
  title_zero = setf("title", character(0)),
  title_num = setf("title", 1),
  title_empty = setf("title", ""),
  schema_num = setf("schema", 123),
  schema_NA = setf("schema", NA_character_),
  schema_bad = setf("schema", "other/1"),
  tool_evil = setf("tool", "evil"),
  tool_num = setf("tool", 123),
  tool_NA = setf("tool", NA_character_),
  tool_vec = setf("tool", c("glyph", "glyph")),
  ts_num = setf("ts", 123),
  ts_NA = setf("ts", NA_character_),
  ts_zero = setf("ts", character(0)),
  snap_num = setf("snap", 123),
  snap_NA = setf("snap", NA_character_),
  snap_vec = setf("snap", c("a", "b")),
  snap_hash_num = setf("snap_hash", 123),
  n_str = setf("n", "10"),
  n_frac = setf("n", 1.5),
  duration_str = setf("duration_s", "1")
)
bad_ok <- TRUE
for (nm in names(bad_cases)) {
  p <- tryCatch(gg_contract_validate(bad_cases[[nm]]), error = function(e) e)
  good <- !inherits(p, "error") && is.character(p) && length(p) >= 1L &&
    !anyNA(p) && any(grepl("^FATAL:", p)) &&
    identical(gg_contract_conforming(bad_cases[[nm]]), FALSE)
  if (!isTRUE(good)) {
    bad_ok <- FALSE
    cat(sprintf("    坏用例未拒绝: %s -> %s\n", nm, paste(p, collapse = "；")))
  }
}
chk("严格标量/类型坏用例全部 FATAL 且 conforming 为标量 FALSE", bad_ok)

weird <- list(
  NULL, NA, 123, "x", list(), list("a"), data.frame(a = 1),
  setf("tables", "oops"), setf("tables", list("oops")),
  setf("tables", list(list(columns = "a", rows = "oops"))),
  setf("tables", list(list(columns = list("a"), rows = "oops"))),
  setf("tables", list(list(columns = list("a"), rows = list("abc")))),
  setf("tables", list(list(columns = list("a"), rows = list(list("a", "b"))))),
  setf("tables", list(list(columns = list("a"), rows = list(list(list("nested")))))),
  setf("tables", list(list(columns = list("a"), rows = list(list(TRUE))))),
  setf("figures", "x.png"), setf("figures", list(NA_character_)),
  setf("figures", list("")), setf("figures", list(1)),
  setf("figures", list("a.png", NA_character_)),
  setf("notes", "not-array"), setf("notes", list(NA_character_)),
  setf("extras", list()), setf("extras", "x"),
  setf("extras", list(geoms = "point")),
  # 具名 list 在 jsonlite 下会序列化成 JSON 对象，绝不能当数组放行
  setf("figures", list(a = "x.png")),
  setf("figures", structure(list("x.png"), names = "")),
  setf("figures", structure(list("x.png"), names = NA_character_)),
  setf("notes", list(a = "hi")),
  setf("rows", list(r = "hi")),
  setf("extras", list(geoms = list(g = "point"))),
  setf("extras", structure(list(geoms = list("point")), names = NA_character_)),
  setf("tables", list(t1 = list(columns = list("a"), rows = list(list("1"))))),
  setf("tables", list(list(columns = list(a = "x", b = "y"), rows = list(list("1", "2"))))),
  setf("tables", list(list(columns = list("x", "y"), rows = list(r1 = list("1", "2"))))),
  setf("tables", list(list(columns = list("x", "y"), rows = list(list(a = "1", b = "2"))))),
  setf("tables", list(list(columns = list("x", "y"),
                           groups = list(g1 = list(label = "组1", span = 2)),
                           rows = list(list("1", "2"))))),
  # 矩阵/带 dim 原子向量不是一维 JSON 字符串数组（会序列化成嵌套数组）
  setf("figures", matrix(c("a.png", "b.png"), nrow = 1L)),
  setf("notes", matrix(c("a", "b"), nrow = 1L)),
  setf("extras", list(geoms = matrix(c("point", "line"), nrow = 1L)))
)
weird_ok <- TRUE
for (i in seq_along(weird)) {
  x <- weird[[i]]
  p <- tryCatch(gg_contract_validate(x), error = function(e) e)
  good <- !inherits(p, "error") && is.character(p) && length(p) >= 1L &&
    !anyNA(p) && any(grepl("^FATAL:", p)) &&
    identical(gg_contract_conforming(x), FALSE)
  if (!isTRUE(good)) {
    weird_ok <- FALSE
    cat(sprintf("    畸形输入 #%d 未稳定返回 FATAL: %s\n", i, paste(p, collapse = "；")))
  }
}
chk("畸形结构（非对象/非数组/标量图/NA 图/标量 geoms）不抛错且 FATAL", weird_ok)
chk("矩阵/带 dim 的原子向量不被当作一维字符串数组", {
  m <- matrix(c("a", "b"), nrow = 1L)
  p1 <- gg_contract_validate(setf("figures", m))
  p2 <- gg_contract_validate(setf("notes", m))
  p3 <- gg_contract_validate(setf("extras", list(geoms = m)))
  !.gg_is_array(m) && !.gg_is_array(array("a", dim = 2L)) &&
    .gg_is_array(c("a", "b")) &&
    any(grepl("^FATAL: figures", p1)) && any(grepl("^FATAL: notes", p2)) &&
    any(grepl("^FATAL: extras.geoms", p3)) &&
    identical(gg_contract_conforming(setf("figures", m)), FALSE)
})

chk("缺 tables 为 FATAL", {
  x <- base_res(); x["tables"] <- list(NULL)
  any(grepl("缺少 tables", gg_contract_validate(x)))
})
chk("figures 必须为数组：标量字符串被拒", {
  p <- gg_contract_validate(setf("figures", "x.png"))
  any(grepl("figures", p)) && any(grepl("^FATAL:", p))
})
chk("figures 每项必须是非空字符串", {
  all(vapply(list(setf("figures", list(NA_character_)),
                  setf("figures", list("")),
                  setf("figures", list(1)),
                  setf("figures", list("ok.png", NA_character_))),
             function(x) any(grepl("^FATAL: figures", gg_contract_validate(x))), logical(1)))
})
chk("非 Glyph 工具允许空 figures", {
  x <- base_res(); x["tool"] <- list("meta"); x["figures"] <- list(list())
  identical(gg_contract_validate(x), character(0)) &&
    identical(gg_contract_conforming(x), TRUE)
})
chk("tables 非数组不崩溃并返回 FATAL 字符", {
  p <- gg_contract_validate(setf("tables", "oops"))
  is.character(p) && any(grepl("^FATAL: tables", p))
})
chk("tables 元素非对象不崩溃", {
  p <- gg_contract_validate(setf("tables", list("oops")))
  any(grepl("表 1 不是对象", p))
})
chk("rows 必须为数组：标量 rows / 标量行被拒", {
  p1 <- gg_contract_validate(setf("tables", list(list(columns = list("a"), rows = "oops"))))
  p2 <- gg_contract_validate(setf("tables", list(list(columns = list("a"), rows = list("abc")))))
  any(grepl("rows 必须为数组", p1)) && any(grepl("第 1 行必须为数组", p2))
})
chk("columns 必须为非空字符串数组", {
  p1 <- gg_contract_validate(setf("tables", list(list(columns = "a", rows = list(list("1"))))))
  p2 <- gg_contract_validate(setf("tables", list(list(columns = list(), rows = list()))))
  any(grepl("columns 必须为非空字符串数组", p1)) &&
    any(grepl("columns 必须为非空字符串数组", p2))
})
chk("行内非标量/逻辑单元格被拒，数字仅 WARN", {
  p_bad <- gg_contract_validate(setf("tables", list(list(columns = list("a"), rows = list(list(list("x")))))))
  p_bool <- gg_contract_validate(setf("tables", list(list(columns = list("a"), rows = list(list(TRUE))))))
  p_num <- gg_contract_validate(setf("tables", list(list(columns = list("a"), rows = list(list(1.5))))))
  any(grepl("^FATAL:.*非标量", p_bad)) && any(grepl("^FATAL:.*非标量", p_bool)) &&
    !any(grepl("^FATAL:", p_num)) && any(grepl("^WARN:", p_num))
})

# groups 两级表头规则
g_base <- function(groups) {
  setf("tables", list(list(columns = list("a", "b", "c"),
                           groups = groups,
                           rows = list(list("1", "2", "3")))))
}
chk("groups span 之和等于列数时通过", {
  x <- g_base(list(list(label = "组1", span = 1), list(label = "组2", span = 2)))
  identical(gg_contract_validate(x), character(0))
})
chk("groups span 之和不等于列数时 FATAL", {
  p <- gg_contract_validate(g_base(list(list(label = "组1", span = 1),
                                         list(label = "组2", span = 1))))
  any(grepl("span 之和", p))
})
chk("groups 不是数组/项不是对象/span 非法时 FATAL 不抛错", {
  p1 <- gg_contract_validate(g_base("oops"))
  p2 <- gg_contract_validate(g_base(list("x")))
  p3 <- gg_contract_validate(g_base(list(list(label = "组1", span = 0))))
  p4 <- gg_contract_validate(g_base(list(list(label = "组1", span = "3"))))
  p5 <- gg_contract_validate(g_base(list(list(label = 123, span = 3))))
  all(vapply(list(p1, p2, p3, p4, p5), function(p) {
    is.character(p) && any(grepl("^FATAL:", p))
  }, logical(1)))
})

# extras 空对象形状与 geoms 数组校验
chk("extras 必须为对象：空 extras=[] 被拒，具名空对象通过", {
  p_empty <- gg_contract_validate(setf("extras", list()))
  x_ok <- base_res(); x_ok["extras"] <- list(structure(list(), names = character(0)))
  any(grepl("extras 必须为对象", p_empty)) &&
    identical(gg_contract_validate(x_ok), character(0))
})
chk("parsed JSON 中 extras.geoms 标量被拒（须为数组）", {
  txt <- paste0('{"schema":"medsuite.result/1","tool":"glyph","method":"m",',
                '"title":"t","tables":[],"figures":["a.png"],',
                '"extras":{"geoms":"point"}}')
  p <- gg_contract_validate(jsonlite::fromJSON(txt, simplifyVector = FALSE))
  any(grepl("extras.geoms", p))
})
chk("snap=null / snap_hash=null 合法；builder 把 NA/零长度 snap 归一化", {
  x <- base_res()
  identical(gg_contract_validate(x), character(0)) &&
    is.null(gg_contract_result("图", "a.png", snap = NA_character_)$snap) &&
    is.null(gg_contract_result("图", "a.png", snap = character(0))$snap)
})

# 8. 规格摘要表：多层、多通道、隐藏层、精确键名、数据源与拼图
sp <- list(
  data = list(source = list(type = "dataset", name = "mtcars")),
  layers = list(
    list(geom = "point", visible = TRUE,
         aes = list(x = list(map = "wt"), y = list(map = "mpg"),
                   color = list(map = "cyl"))),
    list(geom = "smooth",
         aes = list(x = list(map = "hp"), y = list(map = "qsec"),
                   colour = list(map = "am"), fill = list(value = "gear"),
                   group = list(expr = "vs"))),
    list(geom = "bar", visible = FALSE,
         aes = list(x = list(map = "secret"), y = list(map = "hidden")))
  )
)
tab <- .gg_spec_table(sp)
row_val <- function(t, key) {
  for (row in t$rows) if (identical(row[[1]], key)) return(row[[2]])
  NULL
}
chk("多层图汇总全部可见 geoms（含 distinct、排除隐藏层）",
    !is.null(tab) && identical(row_val(tab, "图形类型"), "point、smooth"))
chk("多层图合并 X/Y 轴（跨层去重，含隐藏层排除）",
    identical(row_val(tab, "X 轴"), "wt、hp") &&
      identical(row_val(tab, "Y 轴"), "mpg、qsec"))
chk("分组通道合并 color/colour/fill/group",
    !is.null(row_val(tab, "分组")) &&
      all(vapply(c("cyl", "am", "gear", "vs"), function(v) {
        grepl(v, row_val(tab, "分组"), fixed = TRUE)
      }, logical(1))))
chk("摘要表行全为 2 列字符串数组且合契约", {
  all(vapply(tab$rows, function(row) {
    is.list(row) && length(row) == 2L &&
      all(vapply(row, function(c) is.character(c) && length(c) == 1L && !is.na(c), logical(1)))
  }, logical(1))) &&
    identical(gg_contract_validate(gg_contract_result("图", "a.png", spec = sp)),
              character(0))
})

# $ 部分匹配陷阱：mapper 不应被当作 map；dataset 不应被 data$ 误取
sp_pm <- list(
  dataset = "旧数据",
  data = list(source = list(type = "dataset", name = "iris")),
  layers = list(list(geom = "point",
                     aes = list(x = list(mapper = "错误映射", map = "真实映射"),
                               y = list(map = "Sepal.Length"),
                               color = list(mapper = "错误颜色"))))
)
tab_pm <- .gg_spec_table(sp_pm)
chk("aes 取值精确匹配 map（不被 mapper 干扰）",
    identical(row_val(tab_pm, "X 轴"), "真实映射") &&
      identical(row_val(tab_pm, "Y 轴"), "Sepal.Length"))
chk("仅有 mapper 的分组通道不误报",
    is.null(row_val(tab_pm, "分组")))
chk("data$source 精确读取（不被 dataset 部分匹配误导）",
    identical(row_val(tab_pm, "数据集"), "iris"))

# 用户数据源：name %||% id %||% type
src_spec <- function(src) list(
  data = list(source = src),
  layers = list(list(geom = "point", aes = list(x = list(map = "x"), y = list(map = "y"))))
)
chk("用户数据源无 name 时用 id",
    identical(row_val(.gg_spec_table(src_spec(list(type = "user", id = "u1"))), "数据集"), "u1"))
chk("用户数据源有 name 时优先 name",
    identical(row_val(.gg_spec_table(src_spec(list(type = "user", id = "u1", name = "我的数据"))), "数据集"),
              "我的数据"))
chk("数据源只有 type 时回落 type",
    identical(row_val(.gg_spec_table(src_spec(list(type = "file"))), "数据集"), "file"))

# 拼图规格：combine$active + slots，不能只剩数据集
sp_pw <- list(
  data = list(source = list(type = "dataset", name = "mtcars")),
  layers = list(),
  combine = list(active = TRUE,
                 slots = list(list(pin = "P1", op = "+"), list(pin = "P2", op = "|")))
)
tab_pw <- .gg_spec_table(sp_pw)
chk("拼图规格摘要含图形类型与槽位信息",
    !is.null(tab_pw) && grepl("拼图", row_val(tab_pw, "图形类型") %||% "") &&
      grepl("P1", row_val(tab_pw, "拼图槽位") %||% "") &&
      grepl("P2", row_val(tab_pw, "拼图槽位") %||% ""))
chk("拼图规格仍保留数据集且合契约", {
  rpw <- gg_contract_result("拼图", "a.png", spec = sp_pw, geoms = c("point", "line"))
  identical(row_val(rpw$tables[[1]], "数据集"), "mtcars") &&
    identical(gg_contract_validate(rpw), character(0))
})

# 8b. 真实拼图形状：产品槽位只有 {pin, op}，通过 pin_store 解析子图规格
spec_text <- function(x) as.character(jsonlite::toJSON(x, auto_unbox = TRUE, null = "null", digits = NA))
pin_p1 <- list(
  data = list(source = list(type = "dataset", name = "mtcars")),
  layers = list(
    list(geom = "point", visible = TRUE,
         aes = list(x = list(map = "wt"), y = list(map = "mpg"), colour = list(map = "cyl"))),
    list(geom = "line", visible = TRUE,
         aes = list(x = list(map = "wt"), y = list(map = "mpg"), group = list(map = "cyl")))
  )
)
pin_p3 <- list(
  data = list(source = list(type = "user", id = "u1", name = "我的数据")),
  layers = list(
    list(geom = "smooth", visible = TRUE,
         aes = list(x = list(map = "disp"), y = list(map = "hp"),
                    fill = list(map = "gear"), colour = list(map = "cyl")))
  )
)
fake_pins <- local({
  entries <- list(
    P1 = list(id = "P1", label = "图1", type = "spec", specJson = spec_text(pin_p1)),
    P2 = list(id = "P2", label = "代码图", type = "code",
              code = list(text = "p <- ggplot(df, aes(x, y)) + geom_point(); p", packages = list()),
              data = list(mode = "snapshot"), renderOpts = list()),
    P3 = list(id = "P3", label = "图3", type = "spec", specJson = spec_text(pin_p3)),
    P4 = list(id = "P4", label = "坏规格", type = "spec", specJson = "{not-json")
  )
  # 嵌套拼图：子拼图含 code pin P2 与缺失 pin P9
  entries$P5 <- list(id = "P5", label = "子拼图", type = "spec", specJson = spec_text(list(
    layers = list(), combine = list(active = TRUE, slots = list(
      list(pin = "P2", op = ""), list(pin = "P9", op = "+"))
    ))))
  # 数据源为占位 none 的普通 spec：不得把 "none" 汇总成数据集
  entries$P6 <- list(id = "P6", label = "无数据源", type = "spec", specJson = spec_text(list(
    data = list(source = list(type = "none")),
    layers = list(list(geom = "col", visible = TRUE,
                       aes = list(x = list(map = "cat"), y = list(map = "val"),
                                  fill = list(map = "cat"))))
  )))
  # 自循环与互循环
  entries$P10 <- list(id = "P10", label = "自循环", type = "spec", specJson = spec_text(list(
    layers = list(), combine = list(active = TRUE, slots = list(list(pin = "P10", op = "")))
  )))
  entries$P11 <- list(id = "P11", label = "互循环A", type = "spec", specJson = spec_text(list(
    layers = list(), combine = list(active = TRUE, slots = list(list(pin = "P12", op = "")))
  )))
  entries$P12 <- list(id = "P12", label = "互循环B", type = "spec", specJson = spec_text(list(
    layers = list(), combine = list(active = TRUE, slots = list(list(pin = "P11", op = "")))
  )))
  # 深度链 P20 -> P21 -> ... -> P30；深度到 8 即停止并标记
  for (k in 20:30) {
    sp <- if (k < 30) {
      list(layers = list(), combine = list(active = TRUE, slots = list(
        list(pin = sprintf("P%d", k + 1L), op = ""))))
    } else {
      list(layers = list(list(geom = "point", visible = TRUE,
                              aes = list(x = list(map = "x"), y = list(map = "y")))))
    }
    entries[[sprintf("P%d", k)]] <- list(
      id = sprintf("P%d", k), label = "链", type = "spec", specJson = spec_text(sp)
    )
  }
  list(
    list_full = function() entries,
    get = function(id) {
      it <- entries[[id]]
      if (is.null(it)) NULL else it$specJson %||% NULL
    },
    list = function() lapply(unname(entries), function(it) {
      list(id = it$id, label = it$label, type = it$type %||% "spec")
    })
  )
})
pw_real <- list(
  data = list(source = list(type = "none")),
  layers = list(),
  combine = list(active = TRUE, slots = list(
    list(pin = "P1", op = ""), list(pin = "P2", op = "+"), list(pin = "P3", op = "|"),
    list(pin = "P4", op = "+"), list(pin = "P9", op = "+")
  ))
)
tab_real <- .gg_spec_table(pw_real, pin_store = fake_pins)
chk("真实拼图槽位解析出全部可见子图要素（排除代码图/坏规格/缺失）",
    identical(row_val(tab_real, "图形类型"), "拼图（5 个槽位）") &&
      identical(row_val(tab_real, "图层类型"), "point、line、smooth"))
chk("真实拼图汇总子图 X/Y/分组/数据集",
    identical(row_val(tab_real, "X 轴"), "wt、disp") &&
      identical(row_val(tab_real, "Y 轴"), "mpg、hp") &&
      identical(row_val(tab_real, "分组"), "cyl、gear") &&
      identical(row_val(tab_real, "数据集"), "mtcars、我的数据"))
chk("代码图/坏规格/缺失槽位被明确标注而非静默丢失",
    identical(row_val(tab_real, "代码图槽位"), "P2") &&
      grepl("P4", row_val(tab_real, "未知槽位") %||% "") &&
      grepl("规格 JSON 无法解析", row_val(tab_real, "未知槽位") %||% "", fixed = TRUE) &&
      grepl("P9", row_val(tab_real, "未知槽位") %||% "") &&
      grepl("条目不存在", row_val(tab_real, "未知槽位") %||% "", fixed = TRUE))
chk("gg_contract_spec_table 公开入口支持 state$pin_store",
    identical(gg_contract_spec_table(pw_real, state = list(pin_store = fake_pins)), tab_real))
r_pw <- gg_contract_result("真实拼图", "a.png", code = "p", spec = pw_real, pin_store = fake_pins)
chk("拼图结果自动补齐 method/geoms（不再报 0 个图形要素）",
    identical(r_pw$method, "plot_point") &&
      identical(r_pw$extras$geoms, list("point", "line", "smooth")) &&
      any(grepl("包含 3 个图形要素", unlist(r_pw$notes), fixed = TRUE)))
chk("拼图 notes 说明代码图与非可解析槽位",
    any(grepl("代码图槽位 1 个（P2", unlist(r_pw$notes), fixed = TRUE)) &&
      any(grepl("未知/无法解析槽位 2 个", unlist(r_pw$notes), fixed = TRUE)))
chk("拼图解析结果合契约且 JSON 往返后仍合契约", {
  js_pw <- jsonlite::toJSON(r_pw, auto_unbox = TRUE, null = "null", na = "null", digits = NA)
  identical(gg_contract_validate(r_pw), character(0)) &&
    grepl('"geoms":\\["point","line","smooth"\\]', js_pw) &&
    identical(gg_contract_validate(jsonlite::fromJSON(js_pw, simplifyVector = FALSE)), character(0))
})
r_pw_state <- gg_contract_result("真实拼图", "a.png", spec = pw_real, state = list(pin_store = fake_pins))
chk("gg_contract_result 支持 state$pin_store 且与 pin_store 等价",
    identical(r_pw_state$method, "plot_point") &&
      identical(r_pw_state$extras$geoms, list("point", "line", "smooth")) &&
      identical(r_pw_state$tables[[1]], r_pw$tables[[1]]))
r_pw_override <- gg_contract_result("真实拼图", "a.png", spec = pw_real,
                                    geoms = c("col"), pin_store = fake_pins)
chk("显式 geoms 优先于自动解析（摘要表仍解析槽位）",
    identical(r_pw_override$method, "plot_col") &&
      identical(r_pw_override$extras$geoms, list("col")) &&
      identical(row_val(r_pw_override$tables[[1]], "图层类型"), "point、line、smooth"))
pw_parent <- pw_real; pw_parent$data <- list(source = list(type = "dataset", name = "parent"))
tab_parent <- .gg_spec_table(pw_parent, pin_store = fake_pins)
chk("顶层有数据集时保留顶层并单列子图数据集",
    identical(row_val(tab_parent, "数据集"), "parent") &&
      identical(row_val(tab_parent, "子图数据集"), "mtcars、我的数据"))
pw_code <- list(layers = list(), combine = list(active = TRUE, slots = list(list(pin = "P2", op = ""))))
r_pw_code <- gg_contract_result("代码拼图", "a.png", spec = pw_code, pin_store = fake_pins)
chk("纯代码图拼图：不编造 geoms，标注代码图槽位",
    identical(r_pw_code$method, "plot") && identical(r_pw_code$extras$geoms, list()) &&
      identical(row_val(r_pw_code$tables[[1]], "代码图槽位"), "P2") &&
      any(grepl("包含 0 个图形要素", unlist(r_pw_code$notes), fixed = TRUE)) &&
      any(grepl("代码图槽位 1 个（P2", unlist(r_pw_code$notes), fixed = TRUE)) &&
      identical(gg_contract_validate(r_pw_code), character(0)))
pw_inline <- list(layers = list(), combine = list(active = TRUE, slots = list(
  list(pin = "X", op = "", spec = list(layers = list(list(geom = "point",
    aes = list(x = list(map = "a"), y = list(map = "b"))))))
)))
tab_inline <- .gg_spec_table(pw_inline)
chk("旧的内联子 spec 槽位形状仍可汇总",
    identical(row_val(tab_inline, "图层类型"), "point") &&
      identical(row_val(tab_inline, "X 轴"), "a") &&
      identical(row_val(tab_inline, "Y 轴"), "b"))

# 8c. 嵌套拼图：结构化递归向上传播 code/missing/循环/深度，且数据集不含占位 none
pw_nested <- list(
  data = list(source = list(type = "none")),
  layers = list(),
  combine = list(active = TRUE, slots = list(
    list(pin = "P1", op = ""), list(pin = "P5", op = "+"), list(pin = "P6", op = "+"),
    list(pin = "P10", op = "+"), list(pin = "P11", op = "+"), list(pin = "P20", op = "+")
  ))
)
info_n <- .gg_spec_info(pw_nested, fake_pins)
chk("嵌套拼图结构化 info 向上合并 geoms/X/Y/分组",
    identical(info_n$geoms, c("point", "line", "col")) &&
      identical(info_n$xs, c("wt", "cat")) &&
      identical(info_n$ys, c("mpg", "val")) &&
      identical(info_n$groups, c("cyl", "cat")))
chk("嵌套拼图结构化 info 保留深层 code pin（无 pin_store 时旧行为不受影响）",
    identical(info_n$code, "P2") &&
      identical(.gg_spec_info(pw_nested)$code, character(0)))
chk("嵌套拼图循环/自循环/深度>8 与缺失 pin 最终出现在根 missing",
    all(c("P9（条目不存在）", "P10（循环引用）", "P11（循环引用）",
          "P28（拼图嵌套过深）") %in% info_n$missing) &&
      !any(grepl("P29|P30", info_n$missing)))
chk("结构化 datasets 汇总真实子图数据源并过滤占位 none",
    identical(info_n$datasets, "mtcars") && !("none" %in% info_n$datasets) &&
      identical(.gg_spec_info(list(data = list(source = list(type = "none")),
                                   layers = list(list(geom = "point"))), fake_pins)$datasets,
                character(0)) &&
      is.null(row_val(.gg_spec_table(list(data = list(source = list(type = "none")),
                                          layers = list(list(geom = "point")))),
                      "数据集")))
tab_nested <- .gg_spec_table(pw_nested, pin_store = fake_pins)
chk("嵌套拼图根表标注深层代码图/未知槽位且数据集无 none",
    identical(row_val(tab_nested, "代码图槽位"), "P2") &&
      all(vapply(c("P9", "P10", "P11", "P28"), function(pid) {
        grepl(pid, row_val(tab_nested, "未知槽位") %||% "", fixed = TRUE)
      }, logical(1))) &&
      identical(row_val(tab_nested, "数据集"), "mtcars") &&
      !grepl("none", row_val(tab_nested, "数据集") %||% "", fixed = TRUE) &&
      is.null(row_val(tab_nested, "子图数据集")))
r_nested <- gg_contract_result("嵌套拼图", "a.png", code = "p", spec = pw_nested,
                               pin_store = fake_pins)
chk("嵌套拼图结果 method/geoms/notes 反映全部子图，不停在顶层",
    identical(r_nested$method, "plot_point") &&
      identical(r_nested$extras$geoms, list("point", "line", "col")) &&
      any(grepl("包含 3 个图形要素", unlist(r_nested$notes), fixed = TRUE)) &&
      identical(gg_contract_validate(r_nested), character(0)))
chk("嵌套拼图 notes 含深层代码图槽位与循环/深度/缺失标记",
    any(grepl("代码图槽位 1 个（P2", unlist(r_nested$notes), fixed = TRUE)) &&
      any(grepl("未知/无法解析槽位 4 个", unlist(r_nested$notes), fixed = TRUE)) &&
      all(vapply(c("P9（条目不存在）", "P10（循环引用）", "P11（循环引用）",
                   "P28（拼图嵌套过深）"), function(x) {
        any(grepl(x, unlist(r_nested$notes), fixed = TRUE))
      }, logical(1))))
chk("嵌套拼图 JSON 往返 geoms 为数组且结果仍合契约", {
  js_n <- jsonlite::toJSON(r_nested, auto_unbox = TRUE, null = "null",
                           na = "null", digits = NA)
  grepl('"geoms":\\["point","line","col"\\]', js_n) &&
    identical(gg_contract_validate(jsonlite::fromJSON(js_n, simplifyVector = FALSE)),
              character(0))
})
# 9. conforming / validate 对任意输入稳定返回
chk("validate 对非对象输入返回 FATAL 字符", {
  p <- gg_contract_validate(NULL)
  is.character(p) && length(p) == 1L && grepl("^FATAL:", p)
})
chk("conforming 对畸形输入恒返回标量 FALSE",
    identical(gg_contract_conforming(NULL), FALSE) &&
      identical(gg_contract_conforming("x"), FALSE) &&
      identical(gg_contract_conforming(list()), FALSE))
chk("未使用的 .gg_num 已移除", !exists(".gg_num", inherits = FALSE))

cat(sprintf("\n通过 %d/%d\n", pass, pass + fail))
if (fail > 0L) quit(status = 1L)
