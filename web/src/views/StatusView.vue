<script setup>
import { onMounted, ref } from "vue"
import { get } from "../api"

const status = ref(null)
const problem = ref(null)
async function load() {
  try {
    status.value = await get("status")
    problem.value = null
  } catch (error) {
    problem.value = error.message
  }
}
onMounted(load)
const time = (text) => text?.replace("T", " ").replace(/(\.\d+)?Z?$/, "") ?? ""
</script>

<template>
  <h1>Status</h1>
  <p v-if="problem" class="problem" role="alert">{{ problem }} <button type="button" @click="load">Try again</button></p>
  <template v-if="status && !status.managed"><p class="empty">prostore does not manage this database, so there are no migrations.</p></template>
  <template v-else-if="status">
    <section>
      <h2>Changes from outside</h2>
      <p v-if="status.drift.error" class="problem">{{ status.drift.error }}</p>
      <p v-else-if="!status.drift.repairs.length">The database is as prostore left it.</p>
      <template v-else>
        <p>Someone changed the database directly. The next migration will repair this:</p>
        <ul class="plain"><li v-for="repair in status.drift.repairs" :key="repair">{{ repair }}</li></ul>
      </template>
    </section>
    <section>
      <h2>Migrations</h2>
      <div class="rows">
        <table>
          <thead><tr><th>Number</th><th>State</th><th>Started</th><th>Finished</th><th>Steps</th></tr></thead>
          <tbody>
            <tr v-for="migration in status.migrations" :key="migration.id">
              <td>{{ migration.id }}</td>
              <td>{{ migration.status }}<p v-if="migration.error" class="field-error">{{ migration.error }}</p></td>
              <td>{{ time(migration.started) }}</td>
              <td>{{ time(migration.completed) }}</td>
              <td class="steps">
                <details>
                  <summary>{{ migration.steps.length }}</summary>
                  <ol><li v-for="(step, index) in migration.steps" :key="index">{{ step.kind }}: {{ step.status }}</li></ol>
                </details>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
  </template>
</template>
