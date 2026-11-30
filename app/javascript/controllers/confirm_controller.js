import { Controller } from "@hotwired/stimulus"

// Asks for confirmation before a form is submitted. Use it on forms that opt
// out of Turbo (data-turbo="false"), where data-turbo-confirm has no effect.
// Inline onclick handlers are not an option: the CSP blocks them.
export default class extends Controller {
  static values = { message: String }

  ask(event) {
    if (!window.confirm(this.messageValue)) {
      event.preventDefault()
    }
  }
}
