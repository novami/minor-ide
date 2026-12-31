import SwiftUI

/// The colours of code to choose from, each with a sample of code in them.
struct CodeColorsChoice: View {
	let selected: CodeColors
	let choose: (CodeColors) -> Void
	@Environment(\.colorScheme) private var scheme

	/// Short lines with every kind of token the colours differ in.
	static let sample = """
		// Order total
		class Order {
		  const Vat = 21;
		  function sum($a) {
		    $b = $this->tax($a);
		    return "$b EUR";
		"""

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(Strings.settings.codeColors)
			HStack(spacing: 10) {
				ForEach(CodeColors.allCases, id: \.self) { colors in
					Button { choose(colors) } label: { card(colors) }
						.buttonStyle(.plain)
						.accessibilityLabel(Self.name(colors))
						.accessibilityAddTraits(colors == selected ? .isSelected : [])
				}
			}
		}
	}

	private func card(_ colors: CodeColors) -> some View {
		let isSelected = colors == selected
		return VStack(spacing: 5) {
			Text(AttributedString(code(in: colors)))
				.lineLimit(6)
				.fixedSize()
				.padding(8)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(Color(nsColor: .textBackgroundColor))
				.clipShape(.rect(cornerRadius: 8))
				.overlay {
					RoundedRectangle(cornerRadius: 8)
						.strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
				}
			Text(Self.name(colors)).font(.callout).fontWeight(isSelected ? .semibold : .regular)
		}
		.contentShape(.rect)
	}

	/// In the font of the editor, small enough for three samples side by side.
	private func code(in colors: CodeColors) -> NSAttributedString {
		let font = NSFont(descriptor: EditorView.editorFont.fontDescriptor, size: 9) ?? .monospacedSystemFont(ofSize: 9, weight: .regular)
		let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
		return MarkupText.code(Self.sample, language: "php", font: font, appearance: appearance, isNameBold: false, colors: colors)
	}

	private static func name(_ colors: CodeColors) -> String {
		switch colors {
		case .muted: Strings.settings.colorsMuted
		case .vivid: Strings.settings.colorsVivid
		case .blueSand: Strings.settings.colorsBlueSand
		}
	}
}
