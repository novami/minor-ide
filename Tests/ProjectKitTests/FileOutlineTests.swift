import XCTest
@testable import MinorIDE

final class FileOutlineTests: XCTestCase {
	private func names(_ items: [FileOutline.Item]) -> [String] {
		items.flatMap { [$0.name] + $0.children.map { "  " + $0.name } }
	}

	func testPHPClassWithMembers() throws {
		let source = "<?php namespace App;\nclass A { const X = 1; public $p; function run() {} }\nfunction helper() {}"
		let items = try XCTUnwrap(FileOutline.items(path: "a.php", source: Array(source.utf8)))
		XCTAssertEqual(names(items), ["A", "  X", "  p", "  run", "helper"])
		XCTAssertEqual(String(decoding: Array(source.utf8)[items[0].range], as: UTF8.self), "A")
	}

	func testGoMethodsGroupUnderTheirType() throws {
		let source = "package p\n\ntype S struct{}\n\nfunc (s *S) Run() {}\nfunc Main() {}\nconst (\n\tA = 1\n)\n"
		let items = try XCTUnwrap(FileOutline.items(path: "a.go", source: Array(source.utf8)))
		XCTAssertEqual(names(items), ["S", "  Run", "Main", "A"])
		XCTAssertEqual(String(decoding: Array(source.utf8)[items[0].children[0].range], as: UTF8.self), "Run")
		XCTAssertNil(FileOutline.items(path: "a.txt", source: []))
	}

	/// The items as `name:kind`, their children in brackets. Every range has to hold the name.
	private func tree(_ path: String, _ source: String, file: StaticString = #filePath, line: UInt = #line) -> String {
		func text(_ items: [FileOutline.Item]) -> String {
			items.map { item in
				let name = String(decoding: Array(source.utf8)[item.range], as: UTF8.self)
				XCTAssertEqual(name.split(whereSeparator: \.isWhitespace).joined(separator: " "), item.name, file: file, line: line)
				return item.name + ":" + String("\(item.kind)".prefix(1)) + (item.children.isEmpty ? "" : "[" + text(item.children) + "]")
			}.joined(separator: " ")
		}
		return text(FileOutline.items(path: path, source: Array(source.utf8)) ?? [])
	}

	func testTypeScript() {
		XCTAssertEqual(tree("a.ts", """
		import { a } from 'b' // function no() {}
		export const LIMIT: number = 3, text = `class No {}`
		export let load = async <T>(id: T): Promise<{ a: string }> => { const inner = () => 1; const plain = 2; function deep() {} }
		const { first, second: other, ...rest } = use({ x: 1 })
		export default async function* main({ a = 1 }: { a: number }): { b: string } { if (a) { function hidden() {} } }
		export abstract class User<T extends { id: number }> extends Base implements Named {
			static readonly #count = 0
			private name?: string
			run = (x: number): void => { this.x = { y: 1 } }
			@Input({ a: 1 }) label = 'x'
			constructor(private readonly db: Db) { super() }
			get size(): number { return 1 }
			set size(value: number) {}
			find(id: string): User
			find(id: number): User
			find(id: any): User | { a: 1 } { return x }
			abstract save(): void
			[Symbol.iterator]() { return 1 }
			'quoted-name'() {}
			static { boot() }
		}
		interface Named { name: string; call(a: string): void
			on?: (event: string) => void
			all: Map<string, number> | null
			'on:end': 'a' | 'b'
			'on:stop': 'a'
			[key: string]: unknown }
		type Id = string
			| number
		type Shape = { width: number, height: number }
		declare enum Color { Red = 'r', Blue }
		namespace App.Core { export const inside = 1; export function start() {} }
		let waiting: Map<string, number>
		const type = 1
		foo.function = function named() {}
		"""), "LIMIT:c text:c load:f[inner:f deep:f] first:c other:c rest:c main:f "
			+ "User:t[#count:p name:p run:m label:p constructor:m size:m find:m save:m quoted-name:m] Named:t[name:p call:m on:p all:p on:end:p on:stop:p] "
			+ "Id:t Shape:t[width:p height:p] Color:t[Red:c Blue:c] App.Core:t[start:f] waiting:p type:c")
	}

	func testMoreVariablesInOneDeclaration() {
		XCTAssertEqual(tree("a.ts", """
		let a, b
		let c = 1, d = i++
		const e = new Map<string, number, X>(), f = (x) => { function g() {} }, { h, i: [j] } = k<L, M>(1), n: Map<string, O> = p < q, r = s as T<U, V>
		var
			t = [1, 2],
			u = { v: 1, w() {} }
		for (let x = 0, y = 1; x < y; x++) {}
		const z = 1, // last
			end = 2
		const html = `<p>${rows.map((row) => `<b>${row}, no</b>`).join('')}
		${z}
			x, y`, last = () => `${`a`}`
		save(a, b)
		"""), "a:p b:p c:p d:p e:c f:f[g:f] h:c j:c n:c r:c t:p u:p[w:m] z:c end:c html:c last:f")
	}

	func testObjectsVueAndTests() {
		XCTAssertEqual(tree("store.js", """
		export const useCart = defineStore('cart', { state: () => ({ a: 1 }), limit: 3, actions: { async add(x) {}, 'remove-all': function () {} } })
		const useUser = defineStore('user', () => { const name = ref(''); const save = () => {}; return { name, save } })
		var a = [1] as const
		let b = 1
		module.exports = { b: 2 }
		"""), "useCart:c[state:m actions:p[add:m remove-all:m]] useUser:c[save:f] a:p b:p")
		XCTAssertEqual(tree("A.vue", """
		<template><p @click="function no() {}">{{ x }}</p></template>
		<script setup lang="ts">
		const props = defineProps<{ id: number }>()
		const total = computed(() => 1)
		function save() {}
		</script>
		<script>
		export default { name: 'A', methods: { open() {} }, data() { return {} } }
		</script>
		<style>.a { color: red }</style>
		"""), "props:c total:c save:f default:t[methods:p[open:m] data:m]")
		XCTAssertEqual(tree("a.test.ts", """
		describe('cart', () => {
			beforeEach(() => {})
			it.each([[1, 2]])('adds %i', (a) => { it })
			test('is empty', async () => {})
		})
		"""), "cart:t[adds %i:f is empty:f]")
		// Code being written.
		XCTAssertEqual(tree("a.js", "function a( {\nclass B { x( }\nconst"), "a:f")
	}

	func testLatteAndStyles() {
		XCTAssertEqual(tree("a.latte", """
		{layout '@layout.latte'}
		{block title}T{/block}
		{define row, $a}{if $a}{snippet cells}x{/snippet}{/if}{/define}
		{block content}<div n:snippet="list"><p n:inner-block="item"></p></div>{* {block no}{/block} *}{block $x}{/block}{block #last}{/}{/block}
		{block footer}
		"""), "title:t row:f[cells:p] content:t[list:p item:t last:t] footer:t")
		XCTAssertEqual(tree("a.scss", """
		@use 'x';
		$map: 1; /* .no { } */
		.a,
		.b > a:hover { color: red; &:focus { x: y } .c-#{$i} { } }
		@media (min-width: 1px) { p::after { content: "{"; } }
		// p { }
		"""), ".a, .b > a:hover:t[&:focus:t .c-#{$i}:t] @media (min-width: 1px):f[p::after:t]")
	}
}
