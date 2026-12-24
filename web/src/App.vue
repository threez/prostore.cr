<script setup>
import { computed, onMounted, ref, watch } from "vue"
import { api, loadSession, loadTables, session, tables } from "./api"
import { useKeys } from "./keys"
import { backTo, route, to } from "./router"
import { ui } from "./ui"
import ModalDialog from "./components/ModalDialog.vue"
import HomeView from "./views/HomeView.vue"
import LoginView from "./views/LoginView.vue"
import StatusView from "./views/StatusView.vue"
import TablePage from "./views/TablePage.vue"

const narrow = matchMedia("(max-width: 50rem)")
const sidebar = ref(!narrow.matches && localStorage.getItem("prostore-sidebar") !== "hidden")
const filter = ref("")
const failed = ref(null)

const matching = computed(() => tables.list.filter(({ name }) => name.toLowerCase().includes(filter.value.trim().toLowerCase())))
const groups = computed(() => [
  { title: null, tables: matching.value.filter(({ system }) => !system) },
  { title: "prostore’s own", tables: matching.value.filter(({ system }) => system) },
])
// The middle of a long trail is folded.
const trail = computed(() => {
  const { trail } = route.value
  return trail.length > 5 ? [trail[0], null, ...trail.slice(-3)] : trail
})

async function start() {
  try {
    await loadSession()
    failed.value = null
  } catch (error) {
    failed.value = error.message
  }
}
onMounted(start)
watch(() => session.loggedIn, (loggedIn) => loggedIn && loadTables())
watch(route, ({ label }) => {
  if (narrow.matches) sidebar.value = false
  document.title = `${label}, ${session.title}`
})

function toggleSidebar() {
  sidebar.value = !sidebar.value
  if (!narrow.matches) localStorage.setItem("prostore-sidebar", sidebar.value ? "shown" : "hidden")
}

// The system decides between light and dark until someone chooses.
const root = document.documentElement
root.style.colorScheme = localStorage.getItem("prostore-scheme") ?? ""
function toggleScheme() {
  const dark = getComputedStyle(root).colorScheme === "dark" || (root.style.colorScheme === "" && matchMedia("(prefers-color-scheme: dark)").matches)
  root.style.colorScheme = dark ? "light" : "dark"
  localStorage.setItem("prostore-scheme", root.style.colorScheme)
}

async function logout() {
  await api("POST", "logout").catch(() => {})
  session.loggedIn = false
}

useKeys({ h: toggleSidebar, "?": () => (ui.help = true) })
const shortcuts = [
  ["/", "Search"], ["↑ ↓", "Move between records"], ["Enter", "Open the record"], ["Page up, Page down", "Turn the page"],
  ["n", "New record"], ["e", "Edit the first field"], ["s, or Ctrl+S while typing", "Save"], ["d", "Delete the record"],
  ["Esc", "Leave the field, then the record"], ["h", "Hide or show the tables"], ["?", "This list"],
]
</script>

<template>
  <p v-if="failed" class="problem start" role="alert">{{ failed }} <button type="button" @click="start">Try again</button></p>
  <template v-if="session.ready">
    <!-- Kept while logged out, so that unsaved changes survive an expired session. -->
    <LoginView v-if="!session.loggedIn" />
    <div v-if="session.loggedIn || tables.list.length" v-show="session.loggedIn" class="app" :class="{ 'without-sidebar': !sidebar }">
      <header class="top">
        <button type="button" class="quiet" :aria-expanded="sidebar" aria-controls="tables" @click="toggleSidebar">Tables</button>
        <RouteLink :to="to.home()" fresh class="name">{{ session.title }}</RouteLink>
        <span v-if="session.readOnly" class="chip">read-only</span>
        <nav aria-label="Session">
          <RouteLink :to="to.status()" fresh>Status</RouteLink>
          <button type="button" class="quiet" @click="ui.help = true">Keys</button>
          <button type="button" class="quiet" @click="toggleScheme">Light or dark</button>
          <button v-if="session.login" type="button" class="quiet" @click="logout">Log out</button>
        </nav>
      </header>

      <nav v-show="sidebar" id="tables" class="sidebar" aria-label="Tables">
        <input v-model="filter" type="search" placeholder="Find a table" aria-label="Find a table" />
        <template v-for="group in groups" :key="group.title">
          <template v-if="group.tables.length">
            <h2 v-if="group.title">{{ group.title }}</h2>
            <ul>
              <li v-for="table in group.tables" :key="table.name">
                <RouteLink :to="to.table(table.name)" fresh :aria-current="route.table === table.name || undefined">{{ table.name }}</RouteLink>
              </li>
            </ul>
          </template>
        </template>
        <p v-if="filter && !matching.length" class="empty">No table is called that.</p>
      </nav>

      <main>
        <nav class="trail" aria-label="Where you came from">
          <ol>
            <li v-for="(crumb, index) in trail" :key="index">
              <a v-if="crumb" :href="crumb.hash" :title="crumb.label" @click.exact.prevent="backTo(crumb)">{{ crumb.label }}</a>
              <span v-else>…</span>
            </li>
            <li aria-current="page"><span :title="route.label">{{ route.label }}</span></li>
          </ol>
        </nav>
        <div class="sheet">
          <HomeView v-if="route.name === 'home'" />
          <StatusView v-else-if="route.name === 'status'" />
          <TablePage v-else-if="route.table" :route="route" />
          <p v-else class="empty">There is no such page. <RouteLink :to="to.home()" fresh>Show all tables</RouteLink></p>
        </div>
      </main>
    </div>
  </template>

  <p class="message" role="status"><span v-if="ui.message">{{ ui.message }}</span></p>
  <ModalDialog v-if="ui.question" :key="ui.question.title" :title="ui.question.title" @close="ui.question.answer(false)">
    <p>{{ ui.question.text }}</p>
    <div class="buttons">
      <button v-if="ui.question.no" type="button" @click="ui.question.answer(false)">{{ ui.question.no }}</button>
      <button type="button" :class="ui.question.danger ? 'danger' : 'primary'" @click="ui.question.answer(true)">{{ ui.question.yes }}</button>
    </div>
  </ModalDialog>
  <ModalDialog v-if="ui.help" title="Keys" @close="ui.help = false">
    <dl class="keys"><template v-for="[key, text] in shortcuts" :key="key"><dt>{{ key }}</dt><dd>{{ text }}</dd></template></dl>
    <div class="buttons"><button type="button" class="primary" @click="ui.help = false">Close</button></div>
  </ModalDialog>
</template>
