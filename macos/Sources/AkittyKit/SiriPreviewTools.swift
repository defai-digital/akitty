#if AKITTY_SIRI_PREVIEW
import AppIntents

// Siri tools are an Apple developer preview. Apple offers them only in builds signed with a development
// profile or sent to internal TestFlight testers, and says that adding any tool makes an app's App
// Shortcuts unavailable to Siri. Ordinary builds therefore leave them out, so the ten phrases stay usable.
// Every tool still requires local device authentication, and Request Command still needs the person's
// approval in AkiTTY. Reclaiming is left out: it has no confirmation, and a wrong choice would revoke an
// agent's lease in the background.
@available(macOS 27.3, *) extension NewTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension OpenFolderInTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension NewTerminalTabIntent: ToolIntent {}
@available(macOS 27.3, *) extension SplitTerminalPaneIntent: ToolIntent {}
@available(macOS 27.3, *) extension ShowQuickTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension ShowAgentOverviewIntent: ToolIntent {}
@available(macOS 27.3, *) extension ListTerminalsIntent: ToolIntent {}
@available(macOS 27.3, *) extension GetTerminalStatusIntent: ToolIntent {}
@available(macOS 27.3, *) extension FocusTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension RequestCommandIntent: ToolIntent {}
@available(macOS 27.3, *) extension WaitForTerminalIdleIntent: ToolIntent {}
#endif
