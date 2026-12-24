<script setup>
// Asks for a column and the value it should have.
import { computed, ref, watch } from "vue"
import FieldEditor from "./FieldEditor.vue"
import ModalDialog from "./ModalDialog.vue"
import PickRecord from "./PickRecord.vue"

const props = defineProps({ table: Object })
// "choose" gets a list of columns with their value: a reference can have several.
const emit = defineEmits(["close", "choose"])

// Long or binary values are not worth comparing, only whether there is one.
const comparable = (column) => !["json", "binary"].includes(column.kind)
const columns = computed(() => props.table.columns.filter((column) => comparable(column) || column.nullable))
const name = ref((columns.value.find((column) => ["enum", "bool"].includes(column.kind)) ?? columns.value[0]).name)
const column = computed(() => columns.value.find((column) => column.name === name.value))
const value = ref("")
watch(column, ({ kind }) => (value.value = kind === "flags" ? "0" : ""), { immediate: true })
// Nobody knows keys by heart, so a referenced record can be picked by its name.
const reference = computed(() => props.table.references.find(({ columns }) => columns.includes(name.value)))
const picking = ref(false)
const ready = computed(() => comparable(column.value) && (value.value !== "" || column.value.kind === "string"))
</script>

<template>
  <ModalDialog :title="`Filter ${table.name}`" @close="emit('close')">
    <form class="filter" @submit.prevent="ready && emit('choose', [[name, value]])">
      <label for="filter-column">Column</label>
      <select id="filter-column" v-model="name"><option v-for="{ name } in columns" :key="name">{{ name }}</option></select>
      <template v-if="comparable(column)">
        <label id="filter-value-label" for="filter-value">is</label>
        <button v-if="reference" type="button" class="primary pick" @click="picking = true">Choose from {{ reference.table }}</button>
        <label v-if="reference" for="filter-value" class="type">or enter its {{ reference.targetColumns[reference.columns.indexOf(name)] }}</label>
        <div class="control"><FieldEditor id="filter-value" :key="name" v-model="value" :column="column" /></div>
      </template>
      <div class="buttons">
        <button type="button" @click="emit('close')">Cancel</button>
        <button v-if="column.nullable" type="button" @click="emit('choose', [[name, null]])">Only null</button>
        <button v-if="comparable(column)" type="submit" :class="{ primary: !reference || ready }" :disabled="!ready">Filter</button>
      </div>
    </form>
  </ModalDialog>
  <PickRecord v-if="picking" :reference="reference" @close="picking = false" @choose="(values) => emit('choose', Object.entries(values))" />
</template>
