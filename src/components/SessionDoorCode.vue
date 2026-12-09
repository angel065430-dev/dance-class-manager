<script setup lang="ts">
import { onScopeDispose, ref, watch } from 'vue'
import { supabase } from '@/lib/supabaseClient'

const props = defineProps<{ sessionId: string }>()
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
  <div class="mt-2 text-sm">
    <button
      type="button"
      class="min-h-11 rounded border border-gray-300 px-3"
      :disabled="busy"
      @click="reveal"
    >
      {{ code ? '重新查詢教室密碼' : '查看教室密碼' }}
    </button>
    <p v-if="code" role="status" class="mt-1 break-all font-semibold">教室密碼：{{ code }}</p>
    <p v-else-if="message" role="status" class="mt-1 text-gray-600">{{ message }}</p>
  </div>
</template>
