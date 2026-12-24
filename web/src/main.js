import { createApp } from "vue"
import App from "./App.vue"
import RouteLink from "./components/RouteLink.vue"
import "./style.css"

createApp(App).component("RouteLink", RouteLink).mount("#app")
