<script setup>
import { onMounted, useTemplateRef } from "vue"

defineProps({ title: String })
const emit = defineEmits(["close"])
const dialog = useTemplateRef("dialog")
onMounted(() => dialog.value.showModal())
</script>

<template>
  <dialog ref="dialog" :aria-label="title" @cancel.prevent="emit('close')" @click.self="emit('close')">
    <div class="dialog-body">
      <h2>{{ title }}</h2>
      <slot />
    </div>
  </dialog>
</template>
