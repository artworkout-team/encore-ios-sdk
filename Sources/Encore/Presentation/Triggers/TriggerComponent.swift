// The trigger look parts a skin may style, in the order of the backend's `TRIGGER_COMPONENTS`.
// The trigger skin (TriggerPortalSkin.swift) styles a tagged look by these names.

/// A named part of a trigger look.
enum TriggerComponent: String, CaseIterable, Sendable {
    case triggerBackground, icon, headline, subheadline, cta, arrow, dismissButton
    case countdown, countdownUnit, progress, offerLogo
}
