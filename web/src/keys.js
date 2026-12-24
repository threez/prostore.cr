import { onBeforeUnmount, onMounted } from "vue"

export const isTyping = () => !!document.activeElement?.closest("input:not([type=radio], [type=checkbox]), textarea, select")
export const isDialogOpen = () => !!document.querySelector("dialog[open]")

// `keys` maps a key to a function. They do nothing while typing or in a dialog.
export function useKeys(keys) {
  const listen = (event) => {
    if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey) return
    if (isTyping() || isDialogOpen()) return
    const action = keys[event.key]
    if (action && action(event) !== false) event.preventDefault()
  }
  onMounted(() => addEventListener("keydown", listen))
  onBeforeUnmount(() => removeEventListener("keydown", listen))
}
