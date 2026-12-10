<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  fetchSessionPostponementImpact,
  postponeSession,
  type AdminClassSession,
  type SessionPostponementImpact,
} from '@/services/adminClassSessions'

const props = defineProps<{ session: AdminClassSession; className: string }>()
const emit = defineEmits<{ close: []; saved: [session: AdminClassSession] }>()
const dialog = ref<HTMLDialogElement | null>(null)
const impact = ref<SessionPostponementImpact | null>(null)
const hasRecords = computed(() => impact.value && Object.values(impact.value).some((count) => count > 0))
const time = new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Taipei', timeStyle: 'short' })
const date = ref('')
const start = ref(time.format(new Date(props.session.start_at)))
const end = ref(time.format(new Date(props.session.end_at)))
const saving = ref(false)
const error = ref('')
const errors: Record<string, string> = {
  session_postponement_has_records: '這堂有受影響的紀錄，請先確認處理方式。',
  session_changed: '場次已變更，請重新載入後再試。',
  session_postponement_date_occupied: '該班在這個日期已有場次，請選擇其他日期。',
  invalid_postponement_date_or_time: '請選擇較晚的日期，且結束時間須晚於開始時間。',
}

onMounted(async () => {
  dialog.value?.showModal()
  try {
    impact.value = await fetchSessionPostponementImpact(props.session.id)
  } catch {
    error.value = '無法核對受影響紀錄，請重新開啟視窗後再試。'
  }
})

async function save() {
  if (!impact.value || hasRecords.value || saving.value) return
  saving.value = true
  error.value = ''
  try {
    const schedule = props.session.postponement_pending
      ? { date: date.value, start: start.value, end: end.value }
      : undefined
    const updated = await postponeSession(props.session, schedule)
    emit('saved', updated)
    dialog.value?.close()
  } catch (failure) {
    const message = (failure as { message?: string })?.message
    error.value = (message && errors[message]) || '無法儲存停課與順延設定，請稍後再試。'
    if (message === 'session_postponement_has_records') {
      try {
        impact.value = await fetchSessionPostponementImpact(props.session.id)
      } catch {
        impact.value = null
      }
    }
  } finally {
    saving.value = false
  }
}
</script>

<template>
  <dialog
    ref="dialog"
    aria-labelledby="postpone-title"
    class="m-auto max-h-[85dvh] w-[calc(100%-2rem)] max-w-md overflow-y-auto rounded-xl border border-gray-200 bg-white p-4 text-gray-900 shadow-xl backdrop:bg-black/40"
    @close="emit('close')"
    @cancel="saving && $event.preventDefault()"
  >
    <form class="space-y-4" @submit.prevent="save">
      <h2 id="postpone-title" class="text-lg font-bold">
        {{ session.postponement_pending ? '選定順延日期' : '停課／順延' }}
      </h2>
      <p>{{ className }}・{{ session.session_date }} {{ time.format(new Date(session.start_at)) }}</p>
      <p v-if="impact" class="text-sm">
        受影響紀錄：請假 {{ impact.leave_count }} 筆・補課 {{ impact.makeup_count }} 筆・單堂 {{ impact.single_count }} 筆
      </p>
      <p v-else-if="!error" role="status" class="text-sm">正在核對受影響紀錄…</p>
      <p v-if="hasRecords" class="rounded bg-amber-50 p-3 text-sm text-amber-900">
        這堂已有紀錄，請先確認處理方式。場次、報名及點數資料會保留。
      </p>
      <template v-else-if="session.postponement_pending">
        <label class="block text-sm">新日期（台北時間）
          <input v-model="date" type="date" required class="block min-h-11 rounded border px-2" />
        </label>
        <div class="flex flex-wrap gap-3">
          <label class="text-sm">開始時間
            <input v-model="start" type="time" required class="block min-h-11 rounded border px-2" />
          </label>
          <label class="text-sm">結束時間
            <input v-model="end" type="time" required class="block min-h-11 rounded border px-2" />
          </label>
        </div>
      </template>
      <p v-else class="text-sm">確認後會標示「停課・順延日期待定」，可稍後再選新日期。</p>
      <p v-if="error" role="alert" class="text-sm text-red-700">{{ error }}</p>
      <div class="flex flex-wrap justify-end gap-2">
        <button type="button" class="min-h-11 rounded border px-3" :disabled="saving" @click="dialog?.close()">關閉</button>
        <button
          type="submit"
          class="min-h-11 rounded bg-gray-900 px-3 text-white disabled:opacity-50"
          :disabled="!impact || !!hasRecords || saving"
        >
          {{ session.postponement_pending ? '確認新日期' : '標為順延日期待定' }}
        </button>
      </div>
    </form>
  </dialog>
</template>
