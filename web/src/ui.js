import { reactive } from "vue"

export const ui = reactive({ message: null, question: null, help: false })

let timer
export function say(message) {
  ui.message = message
  clearTimeout(timer)
  timer = setTimeout(() => (ui.message = null), 4000)
}

// Ask with a dialog. The promise is true if `yes` was chosen.
export function ask({ title, text, yes, no = "Cancel", danger = false }) {
  return new Promise((resolve) => {
    ui.question = {
      title, text, yes, no, danger,
      answer: (value) => {
        ui.question = null
        resolve(value)
      },
    }
  })
}
