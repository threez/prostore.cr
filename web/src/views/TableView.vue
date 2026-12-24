<script setup>
import { computed, nextTick, ref, useTemplateRef } from "vue"
import { api, download, listParams, rowParams } from "../api"
import { useKeys } from "../keys"
import { open, remember, replace, route, setLabel, to } from "../router"
import { ask, say } from "../ui"
import { display } from "../values"
import FilterDialog from "../components/FilterDialog.vue"
import RowsTable from "../components/RowsTable.vue"

const props = defineProps({ table: Object, route: Object })
const rows = useTemplateRef("rows")
const view = props.route.view

const state = computed(() => {
  const { page, q, in: index, sort, dir, match } = props.route
  return { page, q, in: index, sort, dir, match }
})
const filtering = ref(false)
function addFilter(column, value) {
  filtering.value = false
  change({ match: [...state.value.match.filter(([name]) => name !== column), [column, value]], page: 1 })
}
const save = () => download("export", listParams(props.table, state.value))
const change = (changes) => replace(to.table(props.table.name, { ...state.value, ...changes }))
const removeFilter = (index) => change({ match: state.value.match.filter((_, position) => position !== index), page: 1 })
const filterText = ([column, value]) => {
  const known = props.table.columns.find(({ name }) => name === column)
  return `${column} is ${value === "" ? "empty" : display(known, value)}`
}
setLabel(props.route.match.length ? `${props.table.name} where ${props.route.match.map(filterText).join(" and ")}` : props.table.name)

const newRecord = computed(() => to.create(props.table.name, Object.fromEntries(state.value.match.filter(([, value]) => value !== null))))
const openRow = (row) => open(to.record(props.table.name, row.key))

let restored = false
function loaded(answer) {
  // The page may have been the last one before some records were deleted.
  const last = Math.max(1, Math.ceil(answer.total / answer.pageSize))
  if (route.value.page > last) return change({ page: last })
  if (restored) return
  restored = true
  nextTick(() => {
    scrollTo(0, view?.scroll ?? 0)
    document.querySelector(".sheet .rows")?.scrollTo(...(view?.rows ?? [0, 0]))
  })
}

async function remove() {
  const row = rows.value?.focusedRow()
  if (!row?.key || !props.table.writable) return
  const name = `${props.table.name} ${row.key.join(", ")}`
  if (!(await ask({ title: `Delete ${name}?`, text: "This cannot be undone.", yes: "Delete", danger: true }))) return
  try {
    await api("DELETE", "row", rowParams(props.table.name, row.key))
    say(`Deleted ${name}`)
    rows.value?.reload()
  } catch (error) {
    ask({ title: `${name} was not deleted`, text: error.message, yes: "Close", no: null })
  }
}

const pass = (event) => rows.value?.key(event)
useKeys({
  "/": () => rows.value?.focusSearch(),
  n: () => props.table.writable && open(newRecord.value),
  d: remove,
  f: () => (filtering.value = true),
  ArrowDown: pass, ArrowUp: pass, PageDown: pass, PageUp: pass,
  // Enter on a link or button is for that.
  Enter: (event) => (document.activeElement?.closest("a, button") ? false : pass(event)),
})
</script>

<template>
  <header class="page-title">
    <h1>{{ table.name }}</h1>
    <div class="title-actions">
      <button type="button" class="quiet" title="Save all records of this list as a CSV file" @click="save">Export CSV</button>
      <RouteLink v-if="table.writable" :to="newRecord" class="button primary">New record</RouteLink>
    </div>
  </header>
  <p v-if="!table.key.length" class="note">This table has no primary key, so its records cannot be opened or changed.</p>
  <RowsTable
    ref="rows" :table="table" :state="state" :start-at="view?.focused" @change="change" @choose="openRow" @loaded="loaded"
    @focus-row="remember({ focused: $event })"
  >
    <span v-for="(filter, index) in state.match" :key="filterText(filter)" class="chip">
      {{ filterText(filter) }}<button type="button" :aria-label="`Remove the filter ${filterText(filter)}`" @click="removeFilter(index)">×</button>
    </span>
    <button type="button" class="quiet" @click="filtering = true">Filter</button>
  </RowsTable>
  <FilterDialog v-if="filtering" :table="table" @close="filtering = false" @choose="addFilter" />
</template>
