<script setup lang="ts">
import { onMounted, ref, watch } from 'vue'
import AdminDailyDoorCode from '@/components/AdminDailyDoorCode.vue'
import AdminSessionRosterDialog from '@/components/AdminSessionRosterDialog.vue'
import AdminSessionPostponementDialog from '@/components/AdminSessionPostponementDialog.vue'
import {
  fetchAdminClassSessions,
  generateAdminClassSessions,
  updateAdminClassSessionStatus,
  updateAdminClassSessionTime,
  type AdminClassSession,
  type ClassSessionStatus,
} from '@/services/adminClassSessions'

const props = defineProps<{
  classId: string
  className: string
}>()

const emit = defineEmits<{
  close: []
}>()

const sessions = ref<AdminClassSession[]>([])
const loading = ref(false)
const generating = ref(false)
const updatingSessionId = ref<string | null>(null)
const errorMessage = ref('')
const successMessage = ref('')
const editingSessionId = ref<string | null>(null)
const rosterSessionId = ref<string | null>(null)
const postponingSession = ref<AdminClassSession | null>(null)
const editStart = ref('')
const editEnd = ref('')

function formatDate(date: string) {
  const [year, month, day] = date.split('-').map(Number)

  if (!year || !month || !day) return date

  const localDate = new Date(year, month - 1, day)
  const weekday = new Intl.DateTimeFormat('zh-TW', {
    weekday: 'short',
  }).format(localDate)

  return `${month}/${day}（${weekday}）`
}

function formatTime(value: string) {
  return new Intl.DateTimeFormat('zh-TW', {
    timeZone: 'Asia/Taipei',
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
  }).format(new Date(value))
}

function editTime(session: AdminClassSession) {
  editingSessionId.value = session.id
  editStart.value = formatTime(session.start_at)
  editEnd.value = formatTime(session.end_at)
  errorMessage.value = ''
  successMessage.value = ''
}

function onPostponementSaved(updated: AdminClassSession) {
  sessions.value = sessions.value.map((session) => session.id === updated.id ? updated : session)
    .sort((a, b) => a.session_date.localeCompare(b.session_date))
  successMessage.value = updated.postponement_pending ? '已標為停課・順延日期待定。' : '已更新順延日期。'
}

async function saveTime(session: AdminClassSession) {
  updatingSessionId.value = session.id
  errorMessage.value = ''
  successMessage.value = ''
  try {
    const updated = await updateAdminClassSessionTime(session, editStart.value, editEnd.value)
    sessions.value = sessions.value.map((item) => item.id === updated.id ? updated : item)
    editingSessionId.value = null
    successMessage.value = '已更新這堂的上課時間。'
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '更新上課時間失敗'
  } finally {
    updatingSessionId.value = null
  }
}

async function loadSessions() {
  loading.value = true
  errorMessage.value = ''

  try {
    sessions.value = await fetchAdminClassSessions(props.classId)
  } catch (err) {
    errorMessage.value =
      err instanceof Error ? err.message : '上課日期載入失敗'
  } finally {
    loading.value = false
  }
}

async function generateSessions() {
  generating.value = true
  errorMessage.value = ''
  successMessage.value = ''

  try {
    const count = await generateAdminClassSessions(props.classId)
    await loadSessions()
    successMessage.value = `已產生／更新 ${count} 個上課日期`
  } catch (err) {
    errorMessage.value =
      err instanceof Error ? err.message : '產生上課日期失敗'
  } finally {
    generating.value = false
  }
}

async function changeStatus(
  session: AdminClassSession,
  status: ClassSessionStatus,
) {
  if (session.status === status) return

  updatingSessionId.value = session.id
  errorMessage.value = ''
  successMessage.value = ''

  try {
    const updated = await updateAdminClassSessionStatus(session.id, status)
    const index = sessions.value.findIndex((item) => item.id === updated.id)

    if (index !== -1) {
      sessions.value[index] = updated
    }
  } catch (err) {
    errorMessage.value =
      err instanceof Error ? err.message : '更新上課狀態失敗'
  } finally {
    updatingSessionId.value = null
  }
}

watch(
  () => props.classId,
  () => {
    editingSessionId.value = null
    rosterSessionId.value = null
    postponingSession.value = null
    void loadSessions()
  },
)

onMounted(() => {
  void loadSessions()
})
</script>

<template>
  <div class="mt-6 rounded-lg border border-gray-200 bg-white p-5">
    <div class="flex flex-wrap items-start justify-between gap-4">
      <div>
        <h2 class="font-bold text-gray-900">上課日期管理</h2>
        <p class="mt-1 text-sm text-gray-500">{{ className }}</p>
      </div>

      <button
        type="button"
        class="text-sm text-gray-500"
        @click="emit('close')"
      >
        關閉
      </button>
    </div>

    <AdminDailyDoorCode :class-id="classId" />

    <div class="mt-4">
      <button
        type="button"
        :disabled="generating"
        class="rounded bg-gray-900 px-4 py-2 text-sm font-medium text-white disabled:opacity-50"
        @click="generateSessions"
      >
        {{ generating ? '產生中...' : '自動產生上課日期' }}
      </button>
    </div>

    <p v-if="successMessage" class="mt-3 text-sm text-green-700">
      {{ successMessage }}
    </p>

    <p v-if="errorMessage" class="mt-3 text-sm text-red-600">
      {{ errorMessage }}
    </p>

    <p v-if="loading" class="mt-4 text-sm text-gray-500">
      載入中...
    </p>

    <div v-else-if="sessions.length > 0" class="mt-5 overflow-x-auto">
      <table class="min-w-full divide-y divide-gray-200 text-sm">
        <thead>
          <tr class="text-left text-gray-500">
            <th class="py-2 pr-4">日期</th>
            <th class="py-2 pr-4">時間</th>
            <th class="py-2 pr-4">狀態</th>
            <th class="py-2 pr-4">操作</th>
          </tr>
        </thead>

        <tbody class="divide-y divide-gray-100">
          <tr
            v-for="session in sessions"
            :key="session.id"
            :class="session.status === 'cancelled' ? 'bg-gray-50 text-gray-400' : ''"
          >
            <td
              class="py-3 pr-4 font-medium"
              :class="session.status === 'cancelled' ? 'line-through' : 'text-gray-900'"
            >
              {{ formatDate(session.session_date) }}
              <p v-if="session.original_session_date && session.original_session_date !== session.session_date" class="text-xs text-gray-600">
                原 {{ formatDate(session.original_session_date) }}
              </p>
            </td>

            <td class="py-3 pr-4">
              <form v-if="editingSessionId === session.id" class="space-y-2" @submit.prevent="saveTime(session)">
                <p class="text-xs text-gray-600">台北時間</p>
                <label class="flex items-center gap-2">開始
                  <input v-model="editStart" type="time" required class="rounded border px-2 py-1" />
                </label>
                <label class="flex items-center gap-2">結束
                  <input v-model="editEnd" type="time" required class="rounded border px-2 py-1" />
                </label>
                <button class="mr-2 rounded border px-2 py-1" type="submit" :disabled="!!updatingSessionId">
                  儲存時間
                </button>
                <button class="rounded border px-2 py-1" type="button" :disabled="!!updatingSessionId" @click="editingSessionId = null">
                  取消編輯
                </button>
              </form>
              <span v-else>{{ formatTime(session.start_at) }}–{{ formatTime(session.end_at) }}</span>
            </td>

            <td class="py-3 pr-4">
              <span
                v-if="session.status === 'scheduled'"
                class="text-green-700"
              >
                正常上課
              </span>
              <span v-else class="font-medium text-red-600">
                {{ session.postponement_pending ? '停課・順延日期待定' : '停課' }}
              </span>
            </td>

            <td class="py-3 pr-4">
              <button
                v-if="session.status === 'scheduled' || session.postponement_pending"
                type="button"
                class="mb-1 mr-2 min-h-11 whitespace-nowrap rounded border border-gray-300 px-3 text-xs font-medium text-gray-900"
                @click="postponingSession = session"
              >
                {{ session.postponement_pending ? '選定順延日期' : '停課／順延' }}
              </button>
              <button
                type="button"
                class="mb-1 mr-2 min-h-11 whitespace-nowrap rounded border border-gray-300 px-3 text-xs font-medium text-gray-900"
                @click="rosterSessionId = session.id"
              >
                查看名單
              </button>
              <button
                v-if="session.status === 'scheduled' && editingSessionId !== session.id"
                type="button"
                :disabled="!!updatingSessionId"
                class="mr-2 rounded border border-gray-300 px-3 py-1 text-xs disabled:opacity-50"
                @click="editTime(session)"
              >
                編輯時間
              </button>
              <button
                v-if="session.status === 'scheduled'"
                type="button"
                :disabled="updatingSessionId === session.id"
                class="rounded border border-red-300 px-3 py-1 text-xs font-medium text-red-700 disabled:opacity-50"
                @click="changeStatus(session, 'cancelled')"
              >
                設為停課
              </button>

              <button
                v-else-if="!session.postponement_pending"
                type="button"
                :disabled="updatingSessionId === session.id"
                class="rounded border border-green-300 px-3 py-1 text-xs font-medium text-green-700 disabled:opacity-50"
                @click="changeStatus(session, 'scheduled')"
              >
                恢復上課
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <p v-else class="mt-4 text-sm text-gray-500">
      尚未產生實際上課日期。
    </p>
    <AdminSessionRosterDialog
      v-if="rosterSessionId"
      :key="rosterSessionId"
      :session-id="rosterSessionId"
      @close="rosterSessionId = null"
    />
    <AdminSessionPostponementDialog
      v-if="postponingSession"
      :key="postponingSession.id"
      :session="postponingSession"
      :class-name="className"
      @saved="onPostponementSaved"
      @close="postponingSession = null"
    />
  </div>
</template>
