// Writes the names of HTML and CSS that the editor completes.
//
// Usage: node Tools/web-data.cjs <node_modules with vscode-css-languageservice and vscode-html-languageservice>   (run from the repository root)
//
// One entry for a line, fields are separated by tabs and lists by "|". Only names are taken, no descriptions.
const fs = require('fs')
const path = require('path')

const packages = path.resolve(process.argv[2])
const { cssData } = require(path.join(packages, 'vscode-css-languageservice/lib/umd/data/webCustomData.js'))
const { colors } = require(path.join(packages, 'vscode-css-languageservice/lib/umd/languageFacts/colors.js'))
const { htmlData } = require(path.join(packages, 'vscode-html-languageservice/lib/umd/languageFacts/data/webCustomData.js'))

const current = (entry) => !['obsolete', 'nonstandard'].includes(entry.status) && !/^[@:]*-/.test(entry.name)
const names = (list) => [...new Set(list.map((entry) => entry.name))]
const sets = new Map(htmlData.valueSets.map((set) => [set.name, names(set.values)]))
// "name", "name=" without a value and "name=a,b" with those it takes.
const attributes = (list) => list.filter(current).map(({ name, valueSet }) => valueSet === 'v' ? name + '=' : sets.has(valueSet) ? name + '=' + sets.get(valueSet).join(',') : name).join('|')

// Missing in the data, or names that never became a standard.
const added = { display: ['inline-grid'] }, dropped = ['flexbox', 'inline-flexbox']

const lines = []
for (const property of cssData.properties.filter(current)) {
  const values = [...names((property.values ?? []).filter(current)), ...(added[property.name] ?? [])]
    .filter((name) => /^[\w-]+(\(\))?$/.test(name) && !dropped.includes(name))
  lines.push(['property', property.name, values.join('|'), property.restrictions?.includes('color') ? 'color' : ''])
}
lines.push(['colors', '', Object.keys(colors).join('|')])
for (const rule of cssData.atDirectives.filter(current)) lines.push(['rule', rule.name])
for (const pseudo of [...cssData.pseudoClasses, ...cssData.pseudoElements].filter(current)) lines.push(['pseudo', pseudo.name])
for (const tag of htmlData.tags.filter(current)) lines.push(['tag', tag.name, attributes(tag.attributes), tag.void ? 'void' : ''])
lines.push(['global', '', attributes(htmlData.globalAttributes)])
fs.writeFileSync('Resources/WebData/names.txt', lines.map((line) => line.join('\t').trimEnd()).join('\n') + '\n')
