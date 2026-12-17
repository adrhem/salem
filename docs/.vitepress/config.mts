import { defineConfig } from 'vitepress'

// The website (plan D37): docs/ as GitHub Pages serves it, English at the root and Spanish under /es/. The plan and the
// App Store notes stay in the repo only. privacy.md keeps its URL: the app links to it.
export default defineConfig({
  title: 'Salem',
  base: '/salem/',
  cleanUrls: true,
  srcExclude: ['plan.md', 'app-store.md'],
  head: [['link', { rel: 'icon', type: 'image/png', href: '/salem/logo.png' }]],
  themeConfig: {
    logo: '/logo.png',
    socialLinks: [{ icon: 'github', link: 'https://github.com/adrhem/salem' }],
    search: {
      provider: 'local',
      options: {
        locales: {
          es: {
            translations: {
              button: { buttonText: 'Buscar', buttonAriaLabel: 'Buscar' },
              modal: {
                displayDetails: 'Mostrar detalles',
                resetButtonTitle: 'Borrar la búsqueda',
                backButtonTitle: 'Cerrar la búsqueda',
                noResultsText: 'Sin resultados para',
                footer: { selectText: 'elegir', navigateText: 'moverse', closeText: 'cerrar' },
              },
            },
          },
        },
      },
    },
  },
  locales: {
    root: {
      label: 'English',
      lang: 'en',
      description: 'A music player for iPhone, iPad and Mac, for the library on your own server.',
      themeConfig: {
        nav: [
          { text: 'Guide', link: '/guide' },
          { text: 'FAQ', link: '/faq' },
          { text: 'Download', link: 'https://github.com/adrhem/salem/releases' },
        ],
        sidebar: [
          {
            text: 'Guide',
            items: [
              { text: 'Getting started', link: '/guide' },
              { text: 'Setting up a server', link: '/servers' },
              { text: 'Playlists and rules', link: '/playlists' },
              { text: 'Your devices', link: '/devices' },
              { text: 'On the Mac', link: '/mac' },
            ],
          },
          { text: 'FAQ', link: '/faq' },
          { text: 'Privacy', link: '/privacy' },
        ],
        footer: { message: 'Open source under the MIT license.', copyright: 'App icons by Angel Decaído.' },
      },
    },
    es: {
      label: 'Español',
      lang: 'es',
      link: '/es/',
      description: 'Un reproductor de música para iPhone, iPad y Mac, para la biblioteca en tu propio servidor.',
      themeConfig: {
        nav: [
          { text: 'Guía', link: '/es/guide' },
          { text: 'Preguntas', link: '/es/faq' },
          { text: 'Descargar', link: 'https://github.com/adrhem/salem/releases' },
        ],
        sidebar: [
          {
            text: 'Guía',
            items: [
              { text: 'Primeros pasos', link: '/es/guide' },
              { text: 'Preparar un servidor', link: '/es/servers' },
              { text: 'Playlists y reglas', link: '/es/playlists' },
              { text: 'Tus dispositivos', link: '/es/devices' },
              { text: 'En el Mac', link: '/es/mac' },
            ],
          },
          { text: 'Preguntas frecuentes', link: '/es/faq' },
          // One page in both languages: the app links to it.
          { text: 'Privacidad', link: '/privacy#politica-de-privacidad' },
        ],
        footer: { message: 'Código abierto con licencia MIT.', copyright: 'Íconos de la app por Angel Decaído.' },
        outline: { label: 'En esta página' },
        docFooter: { prev: 'Anterior', next: 'Siguiente' },
        darkModeSwitchLabel: 'Apariencia',
        sidebarMenuLabel: 'Menú',
        returnToTopLabel: 'Volver arriba',
        langMenuLabel: 'Idioma',
        notFound: {
          title: 'Página no encontrada',
          quote: 'Esta canción no está en la biblioteca.',
          linkText: 'Ir al inicio',
        },
      },
    },
  },
})
