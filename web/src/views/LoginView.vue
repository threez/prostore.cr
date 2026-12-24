<script setup>
import { onMounted, ref, useTemplateRef } from "vue"
import { api, loadSession, session } from "../api"

const password = ref("")
const problem = ref(null)
const busy = ref(false)
const field = useTemplateRef("field")
onMounted(() => field.value.focus())

async function login() {
  busy.value = true
  try {
    await api("POST", "login", {}, { password: password.value })
    await loadSession()
  } catch (error) {
    problem.value = error.message
    password.value = ""
    field.value?.focus()
  } finally {
    busy.value = false
  }
}
</script>

<template>
  <div class="login">
    <form @submit.prevent="login">
      <h1>{{ session.title }}</h1>
      <label for="password">Password</label>
      <input id="password" ref="field" v-model="password" type="password" autocomplete="current-password" required :aria-invalid="!!problem || undefined" />
      <p v-if="problem" class="field-error" role="alert">{{ problem }}</p>
      <button type="submit" class="primary" :disabled="busy">Log in</button>
    </form>
  </div>
</template>
