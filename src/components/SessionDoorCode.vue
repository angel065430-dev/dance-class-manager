<script setup lang="ts">
import { onScopeDispose, ref, watch } from 'vue'
import { supabase } from '@/lib/supabaseClient'

const props = defineProps<{ sessionId: string; beforeWindow?: boolean }>()
const busy = ref(false)
const code = ref('')
const message = ref('')
let expiry: ReturnType<typeof setTimeout> | undefined
let request = 0

function clearCode() {
  clearTimeout(expiry)
  code.value = ''
}

function reset() {
  request++
  clearCode()
  busy.value = false
  message.value = ''
}

watch(() => props.sessionId, reset)
onScopeDispose(reset)

async function reveal() {
  clearCode()
  message.value = ''
  busy.value = true
  const attempt = ++request
  try {
    const { data, error } = await supabase.rpc('rpc_get_my_session_door_code', {
      p_session_id: props.sessionId,
    })
    if (attempt !== request) return
    if (error) throw error
    if (data?.status === 'available') {
      const remaining = Date.parse(data.expires_at) - Date.now()
      if (remaining > 0) {
        code.value = data.code
        expiry = setTimeout(clearCode, remaining)
        return
      }
    }
    message.value = data?.status === 'unpublished' ? '今日教室密碼尚未公布' : '目前無法查看教室密碼'
  } catch {
    if (attempt === request) message.value = '教室密碼查詢失敗，請稍後再試'
  } finally {
    if (attempt === request) busy.value = false
  }
}
</script>

<template>
  <section
    class="mt-2 min-w-0 space-y-3 rounded-xl border border-rose-200 bg-rose-50 p-3 text-sm font-normal text-gray-800"
  >
    <div class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1">
      <h4 class="font-bold text-rose-950">福和教室門禁密碼</h4>
      <p
        v-if="code"
        role="status"
        aria-label="教室密碼"
        class="min-w-0 break-all text-[32px] leading-tight font-bold text-rose-900"
      >
        {{ code }}
      </p>
    </div>
    <div class="space-y-1 leading-5">
      <p><strong>上課前 15 分鐘起可進出。</strong></p>
      <p>輕觸門鎖面板，輸入密碼即可開門。</p>
      <p>一樓大門與 B1 玻璃門使用同一組密碼。</p>
    </div>
    <p v-if="beforeWindow" class="text-gray-600">開課前 2 小時可查看</p>
    <button
      v-else
      type="button"
      class="min-h-11 rounded-lg border border-rose-300 bg-white px-3 font-medium text-rose-900 disabled:opacity-50"
      :disabled="busy"
      @click="reveal"
    >
      {{ code ? '重新查詢教室密碼' : '查看教室密碼' }}
    </button>
    <p v-if="message" role="status" class="text-gray-600">{{ message }}</p>
  </section>
</template>
