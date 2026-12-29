import XCTest
@testable import MinorIDE

final class WebPlaceTests: XCTestCase {
	private func markup(_ text: String, latte: Bool = true) -> String {
		let bytes = Array(text.utf8), place = WebPlace.markup(bytes, isLatte: latte) { WebNames.shared.elements[$0]?.isVoid == true }
		return describe(place, bytes)
	}

	private func style(_ text: String) -> String { describe(WebPlace.style(Array(text.utf8), lineComments: true), Array(text.utf8)) }

	private func describe(_ place: WebPlace?, _ bytes: [UInt8]) -> String {
		guard let place else { return "none" }
		let word = String(decoding: bytes[place.range], as: UTF8.self)
		return switch place {
		case .element: "element " + word
		case .closing(_, let open): "closing \(open ?? "-") " + word
		case .attribute(_, let element, let present): "attribute \(element) \(present.sorted().joined(separator: ",")) " + word
		case .attributeValue(_, let element, let attribute): "value \(element) \(attribute) " + word
		case .property: "property " + word
		case .value(_, let property): "value \(property) " + word
		case .variable: "variable " + word
		case .className: "class " + word
		case .rule: "rule " + word
		case .pseudo: "pseudo " + word
		case .selector: "selector " + word
		}
	}

	func testFindsPlacesInMarkup() {
		XCTAssertEqual(markup("<p>a</p><di"), "element di")
		XCTAssertEqual(markup("<ul><li>a<br></li><li><b>x</b></"), "closing li ")
		XCTAssertEqual(markup("<input type=\"text\" {if $a}disabled{/if} pla"), "attribute input disabled,type pla")
		XCTAssertEqual(markup("<input n:if=\"$a > 1\" type=\"ch"), "value input type ch")
		XCTAssertEqual(markup("<p>text"), "none")
		XCTAssertEqual(markup("<p title=\"a b"), "none")
		XCTAssertEqual(markup("{if $a <b"), "none")
		XCTAssertEqual(markup("<p {"), "none")
		XCTAssertEqual(markup("{"), "none")
		XCTAssertEqual(markup("<a href=\"{link x}\" ta"), "attribute a href ta")
		XCTAssertEqual(markup("<!-- <a"), "none")
		XCTAssertEqual(markup("<script>if (a <b"), "none")
		XCTAssertEqual(markup("<style>p { col"), "property col")
	}

	func testFindsPlacesInStyles() {
		XCTAssertEqual(style(".a { dis"), "property dis")
		XCTAssertEqual(style(".a { color: red; // x: y\n background-c"), "property background-c")
		XCTAssertEqual(style(".a { display: inline-b"), "value display inline-b")
		XCTAssertEqual(style(".a { margin: 0."), "none")
		XCTAssertEqual(style(".a { width: 10p"), "none")
		XCTAssertEqual(style(".a { color: #f"), "none")
		XCTAssertEqual(style(".a { color: var(--ac"), "variable --ac")
		XCTAssertEqual(style(".a { background: url(x"), "none")
		XCTAssertEqual(style(".a { background: linear-gradient(re"), "value background re")
		XCTAssertEqual(style(".a { &:ho"), "pseudo :ho")
		XCTAssertEqual(style("a::be"), "pseudo ::be")
		XCTAssertEqual(style("/* x */ .a .b"), "class b")
		XCTAssertEqual(style("@med"), "rule @med")
		XCTAssertEqual(style(".a { margin: #{$x} au"), "value margin au")
		XCTAssertEqual(style(".a { width: calc(#{$x} + 1px); col"), "property col")
		XCTAssertEqual(style(".a-#{$x} { col"), "property col")
		XCTAssertEqual(style(".a { -webkit-unknown: 0."), "none")
		XCTAssertEqual(style("@media (min-w"), "none")
		XCTAssertEqual(style(".a { } sec"), "selector sec")
	}

	func testReadsNamesAndVariables() {
		let names = WebNames.shared
		XCTAssertTrue(names.properties["display"]?.contains("grid") == true && names.properties["color"]?.contains("tomato") == true)
		XCTAssertTrue(names.attributes(of: "input").contains { $0.name == "type" && $0.values.contains("checkbox") })
		XCTAssertTrue(names.attributes(of: "p").contains { $0.name == "hidden" && $0.isFlag })
		XCTAssertEqual(names.elements["br"]?.isVoid, true)
		XCTAssertNil(names.elements["marquee"])
		let found = WebPlace.variables(in: Array(":root { --accent: #fff; --gap:4px } a { color: var(--accent) } .b--c:hover { }".utf8))
		XCTAssertEqual(found.map(\.name), ["--accent", "--gap"])
		XCTAssertEqual(found.map(\.value), ["#fff", "4px"])
		XCTAssertEqual(WebPlace.variables(in: Array("a {\n\t// The color\n\t--x: url(https://a.b/c); // note\n\t--y: 1;\n\t// --old: 2;\n}".utf8)).map(\.name), ["--x", "--y"])
	}
}
