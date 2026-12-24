<script setup>
import { computed } from "vue"
import { indentJson, isTrue } from "../values"

const props = defineProps({ id: String, column: Object, disabled: Boolean, invalid: Boolean, describedby: String })
// undefined: not set, the database uses its default if there is one
const value = defineModel({ type: String })

const kind = computed(() => props.column.kind)
const unset = computed(() => {
  if (props.column.default) return `default: ${props.column.default}`
  return props.column.nullable || props.column.primary ? "default" : "required"
})
const empty = computed(() => (value.value === null ? "null" : value.value === undefined ? unset.value : ""))
const long = computed(() => ["string", "json", "binary"].includes(kind.value))
const rows = computed(() => Math.min(16, (value.value ?? "").split("\n").reduce((sum, line) => sum + 1 + Math.floor(line.length / 72), 0)))
const shared = computed(() => ({ id: props.id, disabled: props.disabled, "aria-invalid": props.invalid || undefined, "aria-describedby": props.describedby }))

const hints = { time: "YYYY-MM-DD HH:MM:SS", binary: "00 ff", uuid: "00000000-0000-0000-0000-000000000000" }

const visibleFlags = computed(() => props.column.members.filter((member) => member.value !== "0"))
const mask = computed(() => {
  try {
    return BigInt(value.value ?? 0)
  } catch {
    return 0n
  }
})
const hasFlag = (member) => (mask.value & BigInt(member.value)) === BigInt(member.value)
const toggleFlag = (member) => (value.value = String(hasFlag(member) ? mask.value & ~BigInt(member.value) : mask.value | BigInt(member.value)))

const now = () => (value.value = new Date().toISOString().slice(0, 19).replace("T", " "))
</script>

<template>
  <div v-if="kind === 'bool'" class="options" role="radiogroup" :aria-labelledby="`${id}-label`">
    <label v-for="[text, answer] in [['yes', true], ['no', false]]" :key="text">
      <input :id="answer ? id : undefined" type="radio" :name="id" :checked="value != null && isTrue(value) === answer" :disabled="disabled" @change="value = String(answer)" />{{ text }}
    </label>
  </div>

  <div v-else-if="kind === 'enum' && column.members.length <= 6" class="options" role="radiogroup" :aria-labelledby="`${id}-label`">
    <label v-for="(member, index) in column.members" :key="member.name">
      <input :id="index ? undefined : id" type="radio" :name="id" :checked="value === member.wire" :disabled="disabled" @change="value = member.wire" />{{ member.name }}
    </label>
  </div>
  <select v-else-if="kind === 'enum'" v-bind="shared" :value="value ?? ''" @change="value = $event.target.value">
    <option v-if="value == null" value="" disabled>{{ empty }}</option>
    <option v-for="member in column.members" :key="member.name" :value="member.wire">{{ member.name }}</option>
  </select>

  <div v-else-if="kind === 'flags'" class="options" role="group" :aria-labelledby="`${id}-label`">
    <label v-for="(member, index) in visibleFlags" :key="member.name">
      <input :id="index ? undefined : id" type="checkbox" :checked="value != null && hasFlag(member)" :disabled="disabled" @change="toggleFlag(member)" />{{ member.name }}
    </label>
  </div>

  <textarea
    v-else-if="long" v-bind="shared" :rows="rows" :class="{ code: kind !== 'string' }" :placeholder="empty || hints[kind]"
    :spellcheck="kind === 'string'" :value="value ?? ''" @input="value = $event.target.value"
  />
  <input
    v-else v-bind="shared" type="text" autocomplete="off" spellcheck="false" :inputmode="kind === 'int' ? 'numeric' : ['float', 'decimal'].includes(kind) ? 'decimal' : undefined"
    :class="kind" :placeholder="empty || hints[kind]" :value="value ?? ''" @input="value = $event.target.value"
  />

  <button v-if="kind === 'time' && !disabled" type="button" class="quiet" @click="now">Now</button>
  <button v-if="kind === 'json' && !disabled && value" type="button" class="quiet" @click="value = indentJson(value)">Indent</button>
</template>
