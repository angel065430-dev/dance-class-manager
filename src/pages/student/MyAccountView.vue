<script setup lang="ts">
import { reactive, ref } from 'vue'
import { useAuth } from '@/composables/useAuth'
import { changeStudentPin } from '@/services/studentAccounts'
import { validatePin } from '@/utils/pin'

const { isStudent } = useAuth()
const pins = reactive({ currentPin: '', newPin: '', confirmPin: '' })
const fields = [
  { key: 'currentPin', label: '目前的 PIN', autocomplete: 'current-password' },
  { key: 'newPin', label: '新 PIN', autocomplete: 'new-password' },
  { key: 'confirmPin', label: '確認新 PIN', autocomplete: 'new-password' },
] as const
const busy = ref(false)
const error = ref('')
const changed = ref(false)

async function submit() {
  if (busy.value) return
  error.value = ''
  changed.value = false
  const validation = validatePin(pins.newPin)
  if (!validation.ok) {
    error.value = validation.error
    return
  }
  if (pins.newPin !== pins.confirmPin) {
    error.value = '兩次輸入的新 PIN 不一致'
    return
  }
  if (pins.newPin === pins.currentPin) {
    error.value = '新 PIN 必須與目前的 PIN 不同'
    return
  }
  busy.value = true
  try {
    await changeStudentPin(pins.currentPin, pins.newPin, pins.confirmPin)
    pins.currentPin = pins.newPin = pins.confirmPin = ''
    changed.value = true
  } catch (err) {
    error.value = err instanceof Error ? err.message : 'PIN 更改失敗，請稍後再試'
  } finally {
    busy.value = false
  }
}
</script>

<template>
  <section class="mx-auto max-w-md">
    <h1 class="text-xl font-bold text-gray-900">我的帳號</h1>
    <form v-if="isStudent" class="mt-4 space-y-4 rounded border border-gray-200 bg-white p-4" @submit.prevent="submit">
      <h2 class="font-bold text-gray-900">更改 PIN</h2>
      <label v-for="field in fields" :key="field.key" class="block text-sm font-medium">
        {{ field.label }}
        <input
          v-model="pins[field.key]"
          type="password"
          inputmode="numeric"
          maxlength="6"
          pattern="[0-9]{6}"
          :autocomplete="field.autocomplete"
          :disabled="busy"
          required
          class="mt-1 block min-h-11 w-full rounded border border-gray-300 px-3"
        />
      </label>
      <p v-if="error" role="alert" class="text-sm text-red-700">{{ error }}</p>
      <p v-if="changed" role="status" class="text-sm text-green-800">PIN 已更新，下次請用新的 PIN 登入。</p>
      <button type="submit" :disabled="busy" class="min-h-11 rounded-lg bg-rose-800 px-4 font-medium text-white disabled:opacity-50">
        {{ busy ? '更新中…' : '更改 PIN' }}
      </button>
    </form>
  </section>
</template>
