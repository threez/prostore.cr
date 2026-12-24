<script setup>
import { computed, onBeforeUnmount, reactive, watch } from "vue"
import { get, loadTables, tables } from "../api"
import { to } from "../router"

const counts = reactive({})
const own = computed(() => tables.list.filter((table) => !table.system))
let gone = false
onBeforeUnmount(() => (gone = true))

// One after the other: counting a large table takes a while.
watch(own, async (list) => {
  for (const { name } of list) {
    if (gone || own.value !== list) return
    counts[name] = await get("count", { t: name }).then((answer) => answer.count, () => null)
  }
}, { immediate: true })
</script>

<template>
  <header class="page-title"><h1>Tables</h1></header>
  <p v-if="tables.error" class="problem" role="alert">{{ tables.error }} <button type="button" @click="loadTables">Try again</button></p>
  <p v-else-if="!own.length" class="empty">The database has no tables yet. Run your migrations, then reload this page.</p>
  <div v-else class="rows overview">
    <table>
      <thead><tr><th>Name</th><th class="number">Records</th><th class="number">Columns</th></tr></thead>
      <tbody>
        <tr v-for="table in own" :key="table.name">
          <td><RouteLink :to="to.table(table.name)" class="key">{{ table.name }}</RouteLink></td>
          <td class="number">{{ counts[table.name]?.toLocaleString() ?? (counts[table.name] === null ? "?" : "…") }}</td>
          <td class="number">{{ table.columns }}</td>
        </tr>
      </tbody>
    </table>
  </div>
</template>
