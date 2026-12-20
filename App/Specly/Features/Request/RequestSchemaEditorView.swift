import AppKit
import SpeclyCore
import SpeclyOpenAPI
import SwiftUI

/// Standalone JSON Schema editor used in the request `Schema` tab and inside the response `Spec` tab.
/// Lets users paste, generate, format, and validate Draft 2020-12 JSON Schemas with or without an OpenAPI spec.
struct RequestSchemaEditorView: View {
    @Bindable var model: AppModel
    var onValidated: (() -> Void)? = nil
    var onToast: ((String, Tone) -> Void)? = nil

    private var schemaBinding: Binding<String> {
        Binding(
            get: { model.currentCustomSchema },
            set: { model.currentCustomSchema = $0 }
        )
    }

    private var trimmedSchema: String {
        model.currentCustomSchema.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var syntaxError: String? {
        StandaloneSchemaValidator.syntaxError(for: model.currentCustomSchema)
    }

    private var hasLoadedResponse: Bool {
        if case .loaded = model.response { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            headerBar

            ZStack(alignment: .topLeading) {
                TextEditor(text: schemaBinding)
                    .font(Typo.codeSmall)
                    .scrollContentBackground(.hidden)
                    .padding(Space.xs)
                    .frame(minHeight: 220, maxHeight: .infinity)
                    .background(Palette.codeBackground.color, in: RoundedRectangle(cornerRadius: Radius.s, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.s, style: .continuous)
                            .strokeBorder(syntaxError != nil ? Palette.bad.color.opacity(0.6) : Palette.line.color, lineWidth: 1)
                    )
                    .accessibilityLabel(String(localized: "Standalone JSON Schema editor"))

                if trimmedSchema.isEmpty {
                    Text(verbatim: """
                    {
                      "$schema": "https://json-schema.org/draft/2020-12/schema",
                      "type": "object",
                      "required": ["id"],
                      "properties": {
                        "id": { "type": "integer" }
                      }
                    }
                    """)
                    .font(Typo.codeSmall)
                    .foregroundStyle(Palette.faint.color.opacity(0.7))
                    .padding(.horizontal, Space.s + 2)
                    .padding(.vertical, Space.s)
                    .allowsHitTesting(false)
                }
            }

            if let error = syntaxError {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Palette.bad.color)
                    Text(verbatim: error)
                        .font(Typo.caption)
                        .foregroundStyle(Palette.bad.color)
                        .lineLimit(2)
                }
            } else {
                Text("Draft 2020-12 JSON Schema (JSON or YAML). Validated on every response and highlighted directly on response lines.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.faint.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: Space.s) {
            SectionLabel(text: String(localized: "JSON Schema"))
            if !trimmedSchema.isEmpty {
                TagBadge(
                    text: syntaxError == nil ? String(localized: "ACTIVE") : String(localized: "INVALID"),
                    tone: syntaxError == nil ? .ok : .bad
                )
            }
            Spacer(minLength: Space.xs)

            if hasLoadedResponse {
                ActionMorphButton(
                    title: String(localized: "From response"),
                    doneTitle: String(localized: "Generated"),
                    systemImage: "wand.and.stars",
                    kind: .secondary,
                    size: .small,
                    helpText: String(localized: "Infer a starter JSON Schema from the current response body")
                ) {
                    generateFromCurrentResponse()
                }
            }

            if !trimmedSchema.isEmpty {
                ActionMorphButton(
                    title: String(localized: "Format"),
                    doneTitle: String(localized: "Formatted"),
                    systemImage: "text.alignleft",
                    kind: .secondary,
                    size: .small,
                    helpText: String(localized: "Format JSON Schema")
                ) {
                    formatSchema()
                    return true
                }
                .disabled(syntaxError != nil)

                if hasLoadedResponse {
                    ActionMorphButton(
                        title: String(localized: "Validate"),
                        doneTitle: String(localized: "Checked"),
                        systemImage: "checkmark.shield",
                        kind: .secondary,
                        size: .small,
                        helpText: String(localized: "Validate the current response against this JSON Schema")
                    ) {
                        model.validateCurrentResponseWithCustomSchema()
                        onValidated?()
                        onToast?(String(localized: "Validated response against JSON Schema"), .ok)
                        return true
                    }
                    .disabled(syntaxError != nil)
                }

                Button("Clear") {
                    model.currentCustomSchema = ""
                }
                .buttonStyle(.specly(.ghost, size: .small))
                .help("Remove standalone JSON Schema for this request")
            }
        }
    }

    @discardableResult
    private func generateFromCurrentResponse() -> Bool {
        guard case let .loaded(sample, _) = model.response else { return false }
        let bodyData: Data
        if let rawData = sample.rawData {
            bodyData = rawData
        } else if let raw = sample.rawBody {
            bodyData = Data(raw.utf8)
        } else {
            bodyData = Data(JSONDocument.strippingGhostLines(sample.body).utf8)
        }
        guard let generated = StandaloneSchemaValidator.inferSchema(from: bodyData) else {
            onToast?(String(localized: "Current response is not JSON"), .warn)
            return false
        }
        model.currentCustomSchema = generated
        model.validateCurrentResponseWithCustomSchema()
        onToast?(String(localized: "Generated JSON Schema from response"), .ok)
        return true
    }

    private func formatSchema() {
        model.currentCustomSchema = JSONText.format(model.currentCustomSchema)
    }
}
