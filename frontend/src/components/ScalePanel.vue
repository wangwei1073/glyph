<script setup>
// 标度面板：按 aesthetic 管理全部 scale（含次轴）
import { computed, ref } from 'vue'
import { useMetaStore } from '../stores/meta'
import { useSpecStore } from '../stores/spec'
import { useDataStore } from '../stores/data'
import ParamControl from './ParamControl.vue'
import EmptyState from './EmptyState.vue'

const meta = useMetaStore()
const spec = useSpecStore()
const data = useDataStore()

const activeAes = ref('')
const showAdd = ref(false)

const scaleByAes = computed(() => {
  const m = {}
  spec.spec.scales.forEach((s, i) => { m[s.aes] = { ...s, _i: i } })
  return m
})

const availableAes = computed(() => {
  // 当前图层用到的 aes + x/y 常备
  const used = new Set(['x', 'y'])
  for (const l of spec.spec.layers) {
    for (const k of Object.keys(l.aes || {})) used.add(k)
    for (const k of Object.keys(l.aesParams || {})) used.add(k)
  }
  return [...used].filter(a => meta.scalesByAes[a]?.length)
})

const commonParams = computed(() => meta.scaleCommonParams)

// 标度来源包：ggplot2 在前，其余按字母序（ggsci / ggprism / ggthemes …）
const scalePkgs = computed(() => {
  const pkgs = []
  for (const s of meta.scales) {
    if (!pkgs.includes(s.package)) pkgs.push(s.package)
  }
  const core = pkgs.filter(p => p === 'ggplot2')
  return [...core, ...pkgs.filter(p => p !== 'ggplot2').sort()]
})
const pkgLabel = (p) => (p === 'ggplot2' ? 'ggplot2 核心' : p)

function addScale(aes) {
  spec.addScale(aes)
  showAdd.value = false
}
function setType(i, type) {
  spec.setScale(i, { auto: false, type, params: {} }, 'type')
}
function setParam(i, name, v) {
  spec.setScaleParam(i, name, v)
}
function removeScale(i) {
  spec.removeScale(i)
}
// 标度的非参数字段（position / secAxis.*）：走 store 才能进撤销历史
function setScaleField(i, key, v) {
  spec.setScale(i, { [key]: v }, key)
}
function setSec(i, key, v) {
  const sc = spec.spec.scales[i]
  if (!sc || !sc.secAxis) return
  spec.setScale(i, { secAxis: { ...sc.secAxis, [key]: v } }, `secAxis:${key}`)
}

// 次轴
function toggleSec(i) {
  const sc = spec.spec.scales[i]
  if (!sc) return
  spec.setScale(i, {
    secAxis: sc.secAxis ? null : { transform: '~ .', name: '', breaks: null, labels: null }
  })
}

const label = (sc) => {
  const t = meta.scaleTypesOf(sc.aes).find(x => x.type === sc.type)
  return t ? `${t.label}` : sc.type
}
</script>

<template>
  <div class="gg-tab-scroll">
    <div class="scale-add">
      <el-popover v-model:visible="showAdd" placement="bottom-start" :width="220" trigger="click">
        <template #reference>
          <el-button size="small" type="primary" plain>
            <el-icon><Plus /></el-icon>为 aesthetic 添加标度
          </el-button>
        </template>
        <div class="gg-scroll" style="max-height:300px">
          <div v-for="a in availableAes" :key="a" class="geom-chip" style="margin:4px"
            @click="addScale(a)">
            {{ meta.aesByName[a]?.label || a }}
            <span v-if="scaleByAes[a]" style="color:#e8734a">（已有）</span>
          </div>
        </div>
      </el-popover>
    </div>

    <el-collapse v-model="activeAes">
      <el-collapse-item v-for="(sc, si) in spec.spec.scales" :key="sc.aes" :name="sc.aes">
        <template #title>
          <span class="sc-title">
            {{ meta.aesByName[sc.aes]?.label || sc.aes }}
            <span class="sc-type gg-mono">{{ label(sc) || '未选类型' }}</span>
          </span>
        </template>

        <div class="p-row">
          <label>标度函数</label>
          <el-select :model-value="sc.type" size="small" filterable style="width:100%"
            placeholder="选择 scale 类型" @update:model-value="setType(si, $event)">
            <el-option-group v-for="pkg in scalePkgs" :key="pkg"
              :label="pkgLabel(pkg)">
              <el-option v-for="t in meta.scaleTypesOf(sc.aes).filter(x => x.package === pkg)"
                :key="t.fn" :value="t.type" :label="t.label">
                <span class="gg-mono" style="font-size:11px">{{ t.fn }}</span>
              </el-option>
            </el-option-group>
          </el-select>
          <el-button size="small" text type="danger" @click="removeScale(si)">
            <el-icon><Delete /></el-icon>
          </el-button>
        </div>

        <template v-if="sc.type">
          <div class="gg-subhead">该标度专属参数</div>
          <div v-for="p in (meta.scaleTypesOf(sc.aes).find(x => x.type === sc.type)?.params || [])"
            :key="p.name" class="p-row">
            <label>{{ p.label }}</label>
            <ParamControl :schema="p" :model-value="sc.params[p.name] ?? null"
              @update:model-value="setParam(si, p.name, $event)" />
          </div>

          <div class="gg-subhead">通用参数</div>
          <div v-for="p in commonParams.filter(p => !['position', 'sec.axis'].includes(p.name))"
            :key="p.name" class="p-row">
            <label>{{ p.label }}</label>
            <ParamControl :schema="p" :model-value="sc.params[p.name] ?? null"
              @update:model-value="setParam(si, p.name, $event)" />
          </div>

          <div v-if="['x', 'y'].includes(sc.aes)" class="p-row">
            <label>轴位置</label>
            <el-select :model-value="sc.position || ''" size="small" style="width:120px" clearable
              placeholder="默认" @update:model-value="(v) => setScaleField(si, 'position', v || '')">
              <el-option v-for="p in (sc.aes === 'x' ? ['top', 'bottom'] : ['left', 'right'])"
                :key="p" :value="p" :label="p" />
            </el-select>
          </div>

          <div v-if="['x', 'y', 'colour', 'fill'].includes(sc.aes)" class="p-row">
            <label>次轴 sec.axis</label>
            <el-switch :model-value="!!sc.secAxis" size="small" @update:model-value="toggleSec(si)" />
          </div>
          <template v-if="sc.secAxis">
            <div class="p-row">
              <label>变换公式</label>
              <el-input :model-value="sc.secAxis.transform" size="small" class="gg-mono"
                placeholder="~ . * 2" @update:model-value="(v) => setSec(si, 'transform', v)" />
            </div>
            <div class="p-row">
              <label>名称</label>
              <el-input :model-value="sc.secAxis.name" size="small" clearable
                @update:model-value="(v) => setSec(si, 'name', v)" />
            </div>
            <div class="p-row">
              <label>breaks</label>
              <ParamControl :schema="{ name: 'breaks', widget: 'text', exprOk: true }"
                :model-value="sc.secAxis.breaks"
                @update:model-value="(v) => setSec(si, 'breaks', v)" />
            </div>
            <div class="p-row">
              <label>labels</label>
              <ParamControl :schema="{ name: 'labels', widget: 'text', exprOk: true }"
                :model-value="sc.secAxis.labels"
                @update:model-value="(v) => setSec(si, 'labels', v)" />
            </div>
          </template>
        </template>
        <div v-else style="padding:6px 12px;font-size:12px;color:var(--el-text-color-secondary)">
          请先选择标度函数
        </div>
      </el-collapse-item>
    </el-collapse>

    <EmptyState v-if="!spec.spec.scales.length" icon="Odometer" title="还没有自定义标度"
      desc="默认会使用 ggplot2 自动标度；需要改配色、坐标轴范围或变换时再加一个。">
      <el-button size="small" type="primary" :disabled="!availableAes.length"
        @click="showAdd = true">
        <el-icon><Plus /></el-icon>添加标度
      </el-button>
    </EmptyState>
  </div>
</template>

<style scoped>
.scale-add { padding: 9px 12px; border-bottom: 1px solid var(--gg-border); }
.sc-title { display: flex; align-items: center; gap: 8px; }
.sc-type { font-size: 11px; color: var(--gg-accent); }
</style>
