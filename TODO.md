# Version 2 Beta Scope:

### STATUS OF 18.AUG.26
Alright we need to get ourselves together and finally define a scope.
I want one build where i look at it and i can without any doubt say its solid.
STABLE, NO-HALF-ASSED-FEATURES-policy, we remove anything we dont want to support, no mercy.

## FULL FEATURE SCOPE:

- SETUP: enter form (character name, hp and penya) -> fullly automated, no hassles, pointer/value recon
    Current status: works mostly, needs a spinner/dialog still for loading stuff, we will also want to remove the range thing its kind of out of place, it goes into behaviour settings

- ZONES: feature that limits targeting to certain zones
    Current status: fully feature complete, no known bugs.

- WAYPOINTS: feature that lets us define routes that can be patrolled.
    Current status: Missing tests/confirmation of the 'return to closest point on route' setting, also we might have to support teleport waypoints or check if the 'wait at waypoint' setting suffices.

- RADAR VISUALIZATION: Shows monsters and terrain and colliders on the map.
    Current status: The 'I' to ignore colliders feature is buggy: sometimes its not working at all (click ignored)
    Radar ingame-overlay-mode is missing, but plan exists already.
    We need a toggle that prevents monster dots from being dimmed when blocked.
    "Kill laser" feature is broken
    Obstacle memory is a bit bugged it has objects from older maps
    We want to display The map name string we are currently on somewhere and make sure changes are properly detected.
    AOE help tools are not fully fleshed out yet: we detect good zones but we need to ingame show the zone maybe with (stable!) particles again.
    
- STATISTICS: 
    Current status: Complete

- LEADERBOARD:
    Current status: getting scrapped for V2 until further rework in the future.

- BEHAVIOURS: Lets us control the character according to a rule based script.
    Current status: We have ALOT of semi working puzzle pieces but we have yet to properly align them such that the system can fully encompass all the intended usecases.
    There are several behaviours that must be repaired and adjusted in order to be considered fully working here is a list of what is required:

    - Single target farming on a strongly populated map where monsters instantly die
        - also known as 'auto'
        - Current status: the core of it works semi-well, it needs proper integration with all its possible 
        interrupts: - Inventory full, cleaning routine; Penya full, money conversion interaction, Nearby-player detection. So far only the nearby player detection works as intended but it needs more response actions.
        - Sweep path interrupt
        - Configuration page is ugly as fuck and not quite yet intuitive enough.
        - Density steering currently exists again, but can be improved (i think)

    - Aoe farming on a strongly populated map where you collect monsters and then aoe them down.
        - Current status: We need to fully implement this still pretty much, we have a behaviour for this already but it barely works at all right now. We need to create "Aoe Zones" similar to the ones we detect, maybe even just click the little diamond, then say: "use this zone" which creates and visualizes it.

    - Dungeon automation: 
        current status: we should have all the building blocks but we need to properly align them ones more such that they actually are stable and working for all the dungeon use cases
        - Also missing "debuff detection" -> When player gets debuffed -> use debuff removal item (press key)

    - Beastiary farming: Single target farming with very sparse spawns
        current status: can be made to work already with route patroling and kill anything in range logic but needs proper clean up, targets (and thus routes and areas) always change so configuration must be made easier if possible 
        - formerly known as 'hunt'

    
    - BLOCKS clean up:
        Blocks are what i call the Events and action responses.
        - QUESTIONS: 
            - Do we need other behaviours as steps or something like that? would that make our lives easier or more miserable
            - Which blocks do we truly need? which can we scrap again?
            - Variables are a mess? (mostly strings but then theres interpolation? or is there even? idk whats going on here)
            - solve that one problem where the use case is "Use the spell whenever it is off cooldown"
            