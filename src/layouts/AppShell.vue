<script setup lang="ts">
/**
 * AppShell — 全站共用版面與品牌導覽。
 *
 * 導覽列顯示與路由守衛只是 UX 層級的便利，不是安全邊界；
 * 真正的存取控制仍由 Supabase RLS 與角色權限在後端執行。
 */
import { ref, watch } from 'vue'
import { RouterLink, useRoute, useRouter } from 'vue-router'
import { useAuth } from '@/composables/useAuth'

const brandName = 'Zumba with Angel'
const route = useRoute()
const router = useRouter()
const { isLoggedIn, isAdmin, user, logout } = useAuth()
const mobileAdminMenuOpen = ref(false)
const loggingOut = ref(false)
const logoutError = ref('')

watch(
  () => route.fullPath,
  () => {
    mobileAdminMenuOpen.value = false
  },
)

function navigationClass(active: boolean) {
  return active ? 'font-semibold text-pink-600' : 'text-gray-700 transition hover:text-pink-600'
}

async function handleLogout() {
  if (loggingOut.value) return
  const destination = isAdmin.value ? 'admin-login' : 'student-login'
  logoutError.value = ''
  loggingOut.value = true
  try {
    await logout()
    await router.replace({ name: destination })
  } catch {
    logoutError.value = '登出未完成，請稍後再試。'
  } finally {
    loggingOut.value = false
  }
}
</script>

<template>
  <div class="flex min-h-screen flex-col">
    <header class="border-b border-gray-200 bg-white px-4 py-3">
      <div class="mx-auto flex max-w-6xl items-center justify-between gap-3">
        <RouterLink
          :to="{ name: 'home' }"
          :aria-label="`${brandName} 首頁`"
          class="shrink-0 text-base transition sm:text-lg"
        >
          <span class="font-black italic tracking-tight text-gray-950">Zumba</span>
          <span class="ml-1 font-semibold text-pink-600">with Angel</span>
        </RouterLink>

        <nav
          aria-label="主要導覽"
          class="flex flex-wrap items-center justify-end gap-x-3 gap-y-1 whitespace-nowrap text-xs sm:gap-x-4 sm:text-sm"
        >
          <RouterLink to="/courses" :class="navigationClass(route.name === 'courses')">
            <span class="sm:hidden">課程</span>
            <span class="hidden sm:inline">瀏覽課程</span>
          </RouterLink>

          <template v-if="isLoggedIn && !isAdmin">
            <RouterLink
              to="/my-registrations"
              :class="navigationClass(route.name === 'my-registrations')"
            >
              我的報名
            </RouterLink>

            <RouterLink to="/my-account" :class="navigationClass(route.name === 'my-account')">
              我的帳號
            </RouterLink>

            <span class="hidden text-gray-400 sm:inline">{{ user?.phone }}</span>

            <button class="text-gray-700 transition hover:text-pink-600" :disabled="loggingOut" @click="handleLogout">
              登出
            </button>
          </template>

          <template v-else-if="isLoggedIn && isAdmin">
            <div class="relative sm:hidden">
              <button
                type="button"
                class="inline-flex items-center gap-1 font-semibold text-pink-600"
                aria-controls="mobile-admin-menu"
                :aria-expanded="mobileAdminMenuOpen"
                @click="mobileAdminMenuOpen = !mobileAdminMenuOpen"
              >
                管理
                <span aria-hidden="true">{{ mobileAdminMenuOpen ? '▲' : '▼' }}</span>
              </button>

              <div
                v-if="mobileAdminMenuOpen"
                id="mobile-admin-menu"
                class="absolute right-0 z-50 mt-3 w-44 overflow-hidden rounded-xl border border-gray-200 bg-white py-2 text-sm shadow-xl"
              >
                <RouterLink
                  to="/admin/registrations"
                  class="block px-4 py-3 text-gray-700 hover:bg-pink-50 hover:text-pink-700"
                >
                  報名與付款
                </RouterLink>
                <RouterLink
                  to="/admin/students"
                  class="block px-4 py-3 text-gray-700 hover:bg-pink-50 hover:text-pink-700"
                >
                  學生帳號
                </RouterLink>
                <RouterLink
                  to="/admin/classes"
                  class="block px-4 py-3 text-gray-700 hover:bg-pink-50 hover:text-pink-700"
                >
                  期課管理
                </RouterLink>
                <RouterLink
                  to="/admin/terms"
                  class="block px-4 py-3 text-gray-700 hover:bg-pink-50 hover:text-pink-700"
                >
                  期別設定
                </RouterLink>
                <RouterLink
                  to="/admin/venues"
                  class="block px-4 py-3 text-gray-700 hover:bg-pink-50 hover:text-pink-700"
                >
                  場地設定
                </RouterLink>
              </div>
            </div>
            <RouterLink
              to="/admin/registrations"
              :class="[
                'hidden sm:inline',
                navigationClass(route.name === 'admin-registrations'),
              ]"
            >
              管理後台
            </RouterLink>

            <RouterLink
              to="/admin/students"
              :class="['hidden sm:inline', navigationClass(route.name === 'admin-students')]"
            >
              學生帳號
            </RouterLink>

            <RouterLink
              to="/admin/classes"
              :class="['hidden sm:inline', navigationClass(route.name === 'admin-classes')]"
            >
              期課
            </RouterLink>

            <RouterLink
              to="/admin/terms"
              :class="['hidden sm:inline', navigationClass(route.name === 'admin-terms')]"
            >
              期別
            </RouterLink>

            <RouterLink
              to="/admin/venues"
              :class="['hidden sm:inline', navigationClass(route.name === 'admin-venues')]"
            >
              場地
            </RouterLink>

            <button class="text-gray-700 transition hover:text-pink-600" :disabled="loggingOut" @click="handleLogout">
              登出
            </button>
          </template>

          <template v-else>
            <RouterLink to="/login" :class="navigationClass(route.name === 'student-login')">
              <span class="sm:hidden">登入</span>
              <span class="hidden sm:inline">學生登入</span>
            </RouterLink>

            <RouterLink to="/register" :class="navigationClass(route.name === 'student-register')">
              <span class="sm:hidden">註冊</span>
              <span class="hidden sm:inline">學生註冊</span>
            </RouterLink>
          </template>
        </nav>
      </div>
      <p v-if="logoutError" role="alert" class="mx-auto mt-2 max-w-6xl text-sm text-red-700">
        {{ logoutError }}
      </p>
    </header>

    <main class="flex-1 px-4 py-6 sm:py-8">
      <slot />
    </main>

    <footer class="border-t border-pink-100 bg-pink-50/40 px-4 py-7 text-center">
      <p class="text-lg">
        <span class="font-black italic tracking-tight text-gray-950">Zumba</span>
        <span class="ml-1 font-semibold text-pink-600">with Angel</span>
      </p>
      <p class="mt-2 text-xs font-medium tracking-[0.16em] text-gray-500">SHINE. MOVE. SMILE.</p>
      <a
        href="https://www.instagram.com/angel.kao_zin/"
        target="_blank"
        rel="noopener noreferrer"
        class="mt-4 inline-flex min-h-11 items-center justify-center rounded-full bg-pink-600 px-5 py-2.5 text-sm font-semibold text-white shadow-sm transition hover:bg-pink-700 focus:outline-none focus:ring-2 focus:ring-pink-400 focus:ring-offset-2"
        aria-label="在 Instagram 查看 Zumba with Angel"
      >
        Instagram｜@angel.kao_zin
      </a>
    </footer>
  </div>
</template>
