fx_version 'cerulean'
game 'gta5'
lua54 'yes'
server_only 'yes'

name 'ldb'
author 'CaseIRL'
description 'Single file, JSON based database for FiveM with a chained syntax'
version '1.0.0'
repository 'https://github.com/CaseIRL/ldb'

server_scripts {
    'ldb/ldb.lua',

    -- uncomment to load the demo
    --'demo.lua',
}

-- Do NOT add the database/ folder to a files {} block, that would make clients download your data.