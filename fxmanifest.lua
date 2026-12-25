-- Resource Metadata
fx_version 'cerulean'
games { 'gta5' }

author ''
description ''
version '1.0.0'

ui_page 'web/dist/index.html'

shared_scripts {
    '@ox_lib/init.lua',
    'config.lua',
    '@qb-core/shared/locale.lua',
    'locales/vi.lua',
}
client_script 'client/main.lua'

server_scripts {
    '@qbx_core/modules/lib.lua',
    '@oxmysql/lib/MySQL.lua',
    'server/main.lua'
}

files {
    'web/dist/index.html',
    'web/dist/**/*'
}
