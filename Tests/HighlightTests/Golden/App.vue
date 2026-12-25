<script setup lang="ts">
// comment
const list: string[] = ['a']
</script>

<template>
  <!-- note -->
  <ul :class="{ 'is-on': on, off: !on }" class="plain" v-if="list.length > 0 && on">
    <li v-for="x in list" :key="x" @click.stop="open(x,
      'second')">{{ t('a', { b: 1 }) }} text {{ {a: 1}}}</li>
    <Child #item="{ row }" v-model:value='name' disabled />
  </ul>
</template>

<style scoped>
.plain { color: red; }
</style>
