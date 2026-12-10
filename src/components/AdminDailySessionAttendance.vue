<script setup lang="ts">
import { ref, watch } from 'vue'
import AdminSessionRosterDialog from '@/components/AdminSessionRosterDialog.vue'
import { fetchAdminDailyAttendance, type AdminSessionAttendance } from '@/services/adminClassSessions'

const taipeiDate = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'Asia/Taipei',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
})
const taipeiTime = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei',
  timeStyle: 'short',
  hourCycle: 'h23',
})
const date = ref(taipeiDate.format(new Date()))
const sessions = ref<AdminSessionAttendance[]>([])
const loading = ref(false)
const failed = ref(false)
const rosterSessionId = ref<string | null>(null)

function time(value: string) {
  return taipeiTime.format(new Date(value))
}

watch(
  date,
  async (selectedDate, _, onCleanup) => {
    let current = true
    onCleanup(() => { current = false })
    rosterSessionId.value = null
    sessions.value = []
    failed.value = false
    loading.value = Boolean(selectedDate)
    if (!selectedDate) return
    try {
      const result = await fetchAdminDailyAttendance(selectedDate)
      if (current) sessions.value = result
    } catch {
      if (current) failed.value = true
    } finally {
      if (current) loading.value = false
    }
  },
  { immediate: true },
)
</script>

<template>
  <section
    class="mt-6 rounded-lg border border-gray-200 bg-white p-4"
    aria-labelledby="daily-attendance-title"
  >
    <div class="flex flex-wrap items-center justify-between gap-3">
      <h2 id="daily-attendance-title" class="font-bold text-gray-900">依日期看出席</h2>
      <label class="flex flex-wrap items-center gap-2 text-sm text-gray-700">
        上課日期（台北時間）
        <input v-model="date" type="date" class="min-h-11 rounded border border-gray-300 px-2" />
      </label>
    </div>
    <p v-if="loading" role="status" class="mt-3 text-sm text-gray-600">載入當日出席摘要中…</p>
    <p v-else-if="failed" role="alert" class="mt-3 text-sm text-red-700">無法載入當日出席摘要。</p>
    <p v-else-if="!date" class="mt-3 text-sm text-gray-600">請選擇上課日期。</p>
    <p v-else-if="!sessions.length" class="mt-3 text-sm text-gray-600">當天沒有上課堂次。</p>
    <ul v-else class="mt-3 space-y-3">
      <li
        v-for="session in sessions"
        :key="session.session_id"
        class="rounded-lg border border-gray-200 p-3"
      >
        <div class="flex flex-wrap items-start justify-between gap-2">
          <div>
            <h3 class="font-semibold text-gray-900">
              {{ session.class_code ? `${session.class_code}｜` : '' }}{{ session.class_name }}
              <span v-if="session.status === 'cancelled'" class="ml-2 text-sm text-red-700">停課</span>
            </h3>
            <p class="text-sm text-gray-700">{{ time(session.start_at) }}–{{ time(session.end_at) }}</p>
          </div>
          <button
            type="button"
            class="min-h-11 rounded border border-gray-300 px-3 text-sm font-medium"
            @click="rosterSessionId = session.session_id"
          >
            查看名單
          </button>
        </div>
        <p class="mt-2 text-sm font-semibold">
          預計到課／容量 {{ session.expected_attendees }}／{{ session.capacity }} 人
          <span class="ml-2">剩餘 {{ session.remaining_seats }} 席</span>
        </p>
        <ul class="mt-2 flex flex-wrap gap-x-3 gap-y-1 text-sm text-gray-700">
          <li>期課出席 {{ session.term_count }} 人</li>
          <li>請假 {{ session.leave_count }} 人</li>
          <li>補課 {{ session.makeup_count }} 人</li>
          <li>單堂 {{ session.single_count }} 人</li>
          <li>單堂現場待付款 {{ session.on_site_pending_count }} 人</li>
        </ul>
      </li>
    </ul>
    <AdminSessionRosterDialog
      v-if="rosterSessionId"
      :key="rosterSessionId"
      :session-id="rosterSessionId"
      @close="rosterSessionId = null"
    />
  </section>
</template>
