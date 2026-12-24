<script setup>
import { onMounted, reactive, ref, useTemplateRef } from "vue"
import { describe } from "../api"
import ModalDialog from "./ModalDialog.vue"
import RowsTable from "./RowsTable.vue"

const props = defineProps({ reference: Object })
const emit = defineEmits(["close", "choose"])
const table = ref(null)
const error = ref(null)
const rows = useTemplateRef("rows")
const state = reactive({ page: 1, q: "", in: "", sort: "", dir: "asc", match: [] })

onMounted(async () => {
  try {
    table.value = await describe(props.reference.table)
  } catch (problem) {
    error.value = problem.message
  }
})

function choose(row, columns) {
  const value = (name) => row.cells[columns.indexOf(name)]
  const values = Object.fromEntries(props.reference.columns.map((name, index) => [name, value(props.reference.targetColumns[index])]))
  const label = table.value.label && value(table.value.label)
  emit("choose", values, label?.cut ?? label)
}
</script>

<template>
  <ModalDialog :title="`Choose from ${reference.table}`" class="wide" @close="emit('close')" @keydown="rows?.key($event)">
    <p v-if="error" class="problem" role="alert">{{ error }}</p>
    <RowsTable v-if="table" ref="rows" :table="table" :state="state" picking @change="Object.assign(state, $event)" @choose="choose" />
    <div class="buttons"><button type="button" @click="emit('close')">Cancel</button></div>
  </ModalDialog>
</template>
