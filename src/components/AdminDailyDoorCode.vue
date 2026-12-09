<script setup lang="ts">
import { ref, watch } from 'vue'
import { supabase } from '@/lib/supabaseClient'

const props = defineProps<{ classId: string }>()
const parts = new Intl.DateTimeFormat('en', {
  timeZone: 'Asia/Taipei',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
}).formatToParts(new Date())
const date = ref(
  ['year', 'month', 'day'].map((type) => parts.find((part) => part.type === type)?.value).join('-'),
)
const code = ref('')
const enabled = ref(false)
const busy = ref(false)
const message = ref('')

watch(
  () => props.classId,
  async (id, _, onCleanup) => {
    let current = true
    onCleanup(() => {
      current = false
    })
    enabled.value = false
    code.value = ''
    message.value = ''
    const { data } = await supabase
      .from('classes')
      .select('venues!classes_venue_id_fkey(door_codes_enabled)')
      .eq('id', id)
      .single()
    const venue = Array.isArray(data?.venues) ? data.venues[0] : data?.venues
    if (current) enabled.value = venue?.door_codes_enabled === true
  },
  { immediate: true },
)

async function save() {
  busy.value = true
  message.value = ''
  try {
    const { error } = await supabase.rpc('rpc_admin_set_daily_door_code', {
      p_class_id: props.classId,
      p_taipei_date: date.value,
      p_code: code.value,
    })
    if (error) throw error
    code.value = ''
    message.value = '已儲存當日教室密碼'
  } catch {
    message.value = '儲存失敗，請確認日期與密碼後再試'
  } finally {
    busy.value = false
  }
}
</script>

<template>
  <form
    v-if="enabled"
    class="mt-4 space-y-2 rounded border border-gray-200 p-3"
    @submit.prevent="save"
  >
    <h3 class="font-semibold">每日教室密碼</h3>
    <label class="block text-sm"
      >日期（台北時間）
      <input v-model="date" type="date" required class="ml-2 rounded border px-2 py-1" />
    </label>
    <label class="block text-sm"
      >教室密碼
      <input
        v-model="code"
        type="password"
        autocomplete="new-password"
        maxlength="64"
        required
        class="ml-2 max-w-full rounded border px-2 py-1"
      />
    </label>
    <button type="submit" :disabled="busy" class="min-h-11 rounded border px-3">
      儲存當日密碼
    </button>
    <p v-if="message" role="status" class="text-sm">{{ message }}</p>
  </form>
</template>
