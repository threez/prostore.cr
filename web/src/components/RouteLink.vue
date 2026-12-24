<script setup>
import { open } from "../router"

const props = defineProps({ to: String, fresh: Boolean })

function click(event) {
  // Leave new tabs and windows to the browser.
  if (event.button || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return
  event.preventDefault()
  event.stopPropagation()
  open(props.to, { fresh: props.fresh })
}
</script>

<template>
  <a :href="to" @click="click"><slot /></a>
</template>
