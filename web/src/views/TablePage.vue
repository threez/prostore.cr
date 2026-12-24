<script setup>
// Loads the structure of the table, which all of its pages need.
import { ref, watch } from "vue"
import { describe } from "../api"
import { to } from "../router"
import RecordView from "./RecordView.vue"
import TableView from "./TableView.vue"

const props = defineProps({ route: Object })
const table = ref(null)
const problem = ref(null)

async function load() {
  const { table: name } = props.route
  try {
    const answer = await describe(name)
    if (name !== props.route.table) return
    table.value = answer
    problem.value = null
  } catch (error) {
    if (name === props.route.table) problem.value = error.message
  }
}
watch(() => props.route, load, { immediate: true })
</script>

<template>
  <h1 v-if="problem">{{ route.table }}</h1>
  <p v-if="problem" class="empty" role="alert">{{ problem }}. <RouteLink :to="to.home()" fresh>Show all tables</RouteLink></p>
  <template v-else-if="table?.name === route.table">
    <TableView v-if="route.name === 'table'" :key="route.pos" :table="table" :route="route" />
    <RecordView v-else :key="`${route.pos} ${route.hash}`" :table="table" :route="route" />
  </template>
</template>
