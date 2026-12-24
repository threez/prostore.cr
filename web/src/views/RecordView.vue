<script setup>
// An existing record, or a new one if the route is "create".
import { computed, nextTick, onBeforeUnmount, onMounted, reactive, ref } from "vue"
import { api, get, rowParams } from "../api"
import { isDialogOpen, isTyping, useKeys } from "../keys"
import { leave, leaveForGood, setGuard, setLabel, swap, to } from "../router"
import { ask, say } from "../ui"
import { referenceTarget } from "../values"
import FieldEditor from "../components/FieldEditor.vue"
import PickRecord from "../components/PickRecord.vue"

const props = defineProps({ table: Object, route: Object })
const creating = props.route.name === "create"
const saved = ref(null)
const form = reactive({})
const errors = ref({})
const problem = ref(null)
const missing = ref(false)
const saving = ref(false)
const picking = ref(null)
const labels = ref([]) // of the referenced records, in the order of the references
const counts = reactive({})

const name = computed(() => (creating ? `New ${props.table.name}` : `${props.table.name} ${props.route.key.join(", ")}`))
const label = ref(null)
const isChanged = (column) => form[column.name] !== saved.value?.[column.name]
const changed = computed(() => (saved.value ? props.table.columns.filter(isChanged) : []))
// The key identifies the record, so it can only be chosen for a new one.
const isLocked = (column) => !props.table.writable || (!creating && column.primary)
const referenceOf = (column) => {
  const index = props.table.references.findIndex((reference) => reference.columns.includes(column.name))
  return index < 0 ? null : { index, ...props.table.references[index] }
}
const linkOf = (reference) => {
  const target = referenceTarget(reference, (column) => form[column])
  return target && (target.key ? to.record(target.table, target.key) : to.table(target.table, { match: target.match }))
}
const incoming = computed(() =>
  props.table.referencedBy.map((reference) => {
    const values = reference.targetColumns.map((column) => saved.value?.[column] ?? null)
    const match = reference.columns.map((column, index) => [column, values[index]])
    return { ...reference, match, known: values.every((value) => value !== null) }
  }),
)

function fill(values) {
  saved.value = values
  for (const { name } of props.table.columns) form[name] = values[name]
}

async function load() {
  problem.value = null
  try {
    const answer = await get("row", rowParams(props.table.name, props.route.key))
    fill(answer.values)
    errors.value = {}
    labels.value = answer.labels
    label.value = answer.label
    setLabel(answer.label ? `${name.value} ${answer.label}` : name.value)
    countIncoming()
  } catch (error) {
    missing.value = error.status === 404
    problem.value = error.message
  }
}

// A new record can start with references, of which only the key is known.
async function nameReferences() {
  for (const [index, reference] of props.table.references.entries()) {
    const target = () => referenceTarget(reference, (column) => form[column])
    const key = target()?.key
    if (!key) continue
    const text = await get("row", rowParams(reference.table, key)).then((answer) => answer.label, () => null)
    if (String(target()?.key) === String(key)) labels.value[index] = text
  }
}

async function countIncoming() {
  for (const [index, { table, match, known }] of incoming.value.entries()) {
    if (!known) continue
    counts[index] = await get("count", [["t", table], ...match.flatMap(([column, value]) => [["fc", column], ["fv", value]])]).then((answer) => answer.count, () => null)
  }
}

if (creating) {
  // What is not filled in is left to the database, except where it would fail.
  const initial = (column) => {
    if (column.nullable && !column.default) return null
    return column.kind === "flags" && !column.default ? "0" : undefined
  }
  const values = Object.fromEntries(props.table.columns.map((column) => [column.name, initial(column)]))
  fill(values)
  for (const [column, value] of Object.entries(props.route.values)) if (column in values) form[column] = value
  nameReferences()
} else {
  load()
}

function set(column, value) {
  form[column.name] = value
  delete errors.value[column.name]
  const reference = referenceOf(column)
  if (reference) labels.value[reference.index] = null
}

function pick(values, text) {
  for (const column of props.table.columns) if (column.name in values) set(column, values[column.name])
  labels.value[picking.value.index] = text
  picking.value = null
}

async function showErrors(message, fields = {}) {
  errors.value = fields
  problem.value = message
  await nextTick()
  document.querySelector(".field.invalid :is(input, textarea, select)")?.focus()
}

async function save() {
  if (saving.value || !props.table.writable || (!creating && !changed.value.length)) return
  document.activeElement?.blur()
  if (creating) {
    const open = props.table.columns.filter((column) => form[column.name] === undefined && !column.default && !column.nullable && !column.primary)
    if (open.length) return showErrors("Some fields are required", Object.fromEntries(open.map(({ name }) => [name, "required"])))
  }
  saving.value = true
  problem.value = null
  const columns = creating ? props.table.columns.filter(({ name }) => form[name] !== undefined) : changed.value
  const values = Object.fromEntries(columns.map(({ name }) => [name, form[name]]))
  try {
    if (creating) {
      const { key } = await api("POST", "row", { t: props.table.name }, { values })
      setGuard(null)
      say("Record created")
      if (key.length) swap(to.record(props.table.name, key))
      else leaveForGood(to.table(props.table.name))
    } else {
      await api("PATCH", "row", rowParams(props.table.name, props.route.key), { values })
      await load()
      say("Changes saved")
    }
  } catch (error) {
    await showErrors(error.message, error.fields ?? {})
  } finally {
    saving.value = false
  }
}

async function remove() {
  if (creating || !props.table.writable || !saved.value) return
  if (!(await ask({ title: `Delete ${name.value}?`, text: `${label.value ? `“${label.value}” will be deleted. ` : ""}This cannot be undone.`, yes: "Delete", danger: true }))) return
  try {
    await api("DELETE", "row", rowParams(props.table.name, props.route.key))
    setGuard(null)
    say(`Deleted ${name.value}`)
    leaveForGood(to.table(props.table.name))
  } catch (error) {
    problem.value = error.message
  }
}

function discard() {
  fill(saved.value)
  errors.value = {}
  problem.value = null
  if (!creating) load()
}

const close = () => leave(to.table(props.table.name))

useKeys({ s: save, d: remove, Escape: close, e: () => document.querySelector(".field :is(input, textarea, select):not(:disabled)")?.focus() })

function shortcuts(event) {
  if (isDialogOpen()) return
  if ((event.ctrlKey || event.metaKey) && ["s", "Enter"].includes(event.key)) {
    event.preventDefault()
    save()
  } else if (event.key === "Escape" && isTyping()) {
    // The first Escape leaves the field, the second one the record.
    event.preventDefault()
    document.activeElement.blur()
  }
}
const warn = (event) => changed.value.length && event.preventDefault()

onMounted(() => {
  setGuard({
    changed: () => changed.value.length > 0,
    confirm: () => ask({
      title: "Leave without saving?",
      text: `Your changes to ${changed.value.map(({ name }) => name).join(", ")} will be lost.`,
      yes: "Leave", no: "Keep editing", danger: true,
    }),
  })
  addEventListener("keydown", shortcuts, true)
  addEventListener("beforeunload", warn)
  if (!creating) scrollTo(0, props.route.view?.scroll ?? 0)
})
onBeforeUnmount(() => {
  setGuard(null)
  removeEventListener("keydown", shortcuts, true)
  removeEventListener("beforeunload", warn)
})
</script>

<template>
  <header class="page-title">
    <h1>{{ name }} <span v-if="label" class="record-label">{{ label }}</span></h1>
  </header>
  <p v-if="missing" class="empty">There is no such record. It may have been deleted.
    <RouteLink :to="to.table(table.name)" fresh>Show all of {{ table.name }}</RouteLink>
  </p>
  <p v-else-if="problem && !saved" class="problem" role="alert">{{ problem }} <button type="button" @click="load">Try again</button></p>

  <form v-if="saved" class="record" @submit.prevent="save">
    <div v-for="column in table.columns" :key="column.name" class="field" :class="{ changed: isChanged(column), invalid: errors[column.name] }" :data-column="column.name">
      <div class="field-name">
        <label :id="`field-${column.name}-label`" :for="`field-${column.name}`">{{ column.name }}</label>
        <span class="type">{{ column.type }}{{ column.primary ? ", key" : "" }}<template v-if="isChanged(column) && !creating">, changed</template></span>
      </div>
      <div class="field-value">
        <div class="control">
          <FieldEditor
            :id="`field-${column.name}`" :model-value="form[column.name]" :column="column" :disabled="isLocked(column)"
            :invalid="!!errors[column.name]" :describedby="errors[column.name] && `field-${column.name}-error`" @update:model-value="set(column, $event)"
          />
          <button v-if="referenceOf(column) && !isLocked(column)" type="button" class="quiet" @click="picking = referenceOf(column)">Choose</button>
          <button
            v-if="column.nullable && !isLocked(column) && form[column.name] !== null" type="button" class="quiet"
            :aria-label="`Set ${column.name} to null`" @click="set(column, null)"
          >Set to null</button>
          <span v-if="form[column.name] === null && ['bool', 'enum', 'flags'].includes(column.kind)" class="null">null</span>
        </div>
        <p v-if="errors[column.name]" :id="`field-${column.name}-error`" class="field-error">{{ errors[column.name] }}</p>
        <p v-if="referenceOf(column) && linkOf(referenceOf(column))" class="field-reference">
          <RouteLink :to="linkOf(referenceOf(column))" class="reference">
            {{ labels[referenceOf(column).index] ?? `Open ${referenceOf(column).table}` }}
          </RouteLink>{{ " " }}<span v-if="labels[referenceOf(column).index]" class="type">in {{ referenceOf(column).table }}</span>
        </p>
      </div>
    </div>

    <div v-if="table.writable" class="actions">
      <button type="submit" class="primary" :disabled="saving || (!creating && !changed.length)">{{ creating ? "Create record" : "Save changes" }}</button>
      <button v-if="changed.length && !creating" type="button" @click="discard">Discard changes</button>
      <button v-if="creating" type="button" @click="close">Cancel</button>
      <p v-if="problem" class="problem" role="alert">{{ problem }}</p>
      <button v-if="!creating" type="button" class="danger" @click="remove">Delete</button>
    </div>
  </form>

  <section v-if="saved && !creating && incoming.length" class="incoming">
    <h2>Referenced by</h2>
    <ul>
      <li v-for="(reference, index) in incoming" :key="index">
        <template v-if="reference.known">
          <RouteLink :to="to.table(reference.table, { match: reference.match })" class="reference">{{ reference.table }}</RouteLink>
          <span class="type">by {{ reference.columns.join(", ") }}</span>
          <span class="count">{{ counts[index]?.toLocaleString() ?? "…" }}</span>
          <RouteLink v-if="reference.writable" :to="to.create(reference.table, reference.match)" class="button quiet">Add</RouteLink>
        </template>
      </li>
    </ul>
  </section>

  <PickRecord v-if="picking" :reference="picking" @close="picking = null" @choose="pick" />
</template>
